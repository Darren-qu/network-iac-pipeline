"""Filters for hierarchical (EOS, NX-OS) and flat (NVUE) owned config."""
import re

SEP = " :: "


def owned_lines(text, owned_regex, contexts):
    """Reduce a config to the lines the model owns, each one self-contained.

    An unindented line that matches owned_regex is kept as it is.
    An unindented line listed in contexts opens a block. Every indented line under it
    is kept with its parents: 'context :: child', or 'context :: parent :: child' for a
    nested block. A blank or unindented '!' line closes the block, an indented '!' is
    only a separator.
    """
    owned = re.compile(owned_regex)
    opened = set(contexts)
    result, stack = [], []
    for raw in text.splitlines():
        line = raw.strip()
        if not line:
            stack = []
            continue
        indent = len(raw) - len(raw.lstrip())
        if indent == 0:
            stack = [(0, line)] if line in opened else []
            if line != "!" and owned.match(line):
                result.append(line)
        elif line != "!" and stack:
            while stack[-1][0] >= indent:
                stack.pop()
            result.append(SEP.join([text_ for _, text_ in stack] + [line]))
            stack.append((indent, line))
    return result


def build_remediation(missing, extra, negate_regex, negate_with, singleton_regex=None, block_regex=None):
    """Turn missing and extra owned lines into commands: additions first, then removals.

    singleton_regex matches settings that hold one value (description, access VLAN).
    A removal is dropped when an addition sets the same setting, because the new
    value already replaced the old one.
    block_regex matches a line that opens a block (address-family): when it has no
    children of its own it is sent followed by 'exit'.
    """
    singleton = re.compile(singleton_regex) if singleton_regex else None
    opener = re.compile(block_regex) if block_regex else None

    def split(line):
        *parents, command = line.split(SEP)
        return tuple(parents), command

    def key(parents, command):
        match = singleton.match(command) if singleton else None
        return (parents, match.group(0)) if match else None

    def commands(pairs, render):
        # An entry that is the parent of another entry is only an opener: its children carry it.
        paths = {parents + (command,) for parents, command in pairs}
        covered = {path[:i] for path in paths for i in range(1, len(path))}
        pairs = [(p, c) for p, c in pairs if p + (c,) not in covered]
        out = [render(c) for p, c in pairs if not p]
        groups = {}
        for parents, command in pairs:
            if parents:
                groups.setdefault(parents[0], []).append((parents[1:], command))
        # a VLAN has to exist before a port uses it; everything else keeps the model's order
        for top in sorted(groups, key=lambda t: not t.startswith("vlan ")):
            out.append(top)
            opened = ()
            for parents, command in groups[top]:
                common = 0
                while common < min(len(opened), len(parents)) and opened[common] == parents[common]:
                    common += 1
                out += ["exit"] * (len(opened) - common)
                out += list(parents[common:])
                opened = parents
                out.append(render(command))
                if opener and opener.match(command):
                    out.append("exit")
            out += ["exit"] * (len(opened) + 1)
        return out

    adds = [split(line) for line in missing]
    replaced = {key(p, c) for p, c in adds} - {None}
    removes = [(p, c) for p, c in map(split, extra) if key(p, c) not in replaced]
    return commands(adds, lambda cmd: cmd) + commands(
        removes, lambda cmd: re.sub(negate_regex, negate_with, cmd)
    )


class FilterModule:
    def filters(self):
        return {"owned_lines": owned_lines, "build_remediation": build_remediation}
