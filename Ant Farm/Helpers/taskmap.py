#!/usr/bin/env python3
"""Maps an Ansible project's tasks to what they depend on, for Ant Farm's Find Best Tags.

Ant Farm runs this with the Python that ansible-playbook uses, so Ansible's own
loader reads the playbooks the same way a run does. It reads a JSON request from
the file in $ANTFARM_TASKMAP_REQUEST and writes JSON to $ANTFARM_TASKMAP_OUTPUT
(Ansible prints its own messages to stdout).

For every task in the playbooks it reports where the task is written (including
the blocks, imports, and role entries around it), its tags, the variables it
reads, the variables it registers or sets, and the templates and files it uses,
with loops worked out for each host. For each changed variable file it reports
which variable names changed, comparing the old and new values; it never
reports a value.

Standard library, Ansible, Jinja, and PyYAML only. Works on ansible-core 2.15
and later.
"""

import fnmatch
import json
import os
import re
import sys
import traceback

REQUEST = os.environ.get("ANTFARM_TASKMAP_REQUEST")
OUTPUT = os.environ.get("ANTFARM_TASKMAP_OUTPUT")

# Lookups that only read data. Templating a loop or a path runs lookups, and others,
# such as pipe or password, run commands or write files.
SAFE_LOOKUPS = {
    "items", "list", "flattened", "indexed_items", "together", "nested", "dict",
    "subelements", "sequence", "env", "vars", "varnames", "first_found", "file",
    "fileglob", "template", "config", "inventory_hostnames", "random_choice", "unvault",
}
# Loops whose items are paths of files the task reads.
FILE_LOOPS = {"file", "template", "fileglob", "first_found"}
# Variables that come from the inventory or Ansible, not from facts.
NOT_FACTS = {
    "ansible_host", "ansible_port", "ansible_user", "ansible_connection", "ansible_become",
    "ansible_become_user", "ansible_python_interpreter", "ansible_check_mode", "ansible_play_hosts",
    "ansible_play_batch", "ansible_search_path", "ansible_version", "ansible_ssh_host", "ansible_ssh_user",
}
MAX_HOSTS = 40
# Modules that read a file from the control machine, and the arguments that name it.
LOCAL_SOURCES = {
    "template": ("src",), "copy": ("src",), "unarchive": ("src",), "script": ("cmd", "_raw_params"),
    "synchronize": ("src",), "patch": ("src",),
    "win_template": ("src",), "win_copy": ("src",),
}

warnings = []


def warn(message):
    if message not in warnings:
        warnings.append(message)


def main():
    with open(REQUEST) as f:
        request = json.load(f)

    os.chdir(request["directory"])
    from ansible.plugins.loader import init_plugin_loader
    init_plugin_loader([])

    from ansible.cli.playbook import PlaybookCLI
    argv = ["ansible-playbook"]
    for path in request.get("inventory", []):
        argv += ["-i", path]
    # Extra arguments such as -e and --vault-id change what the playbooks do.
    argv += request.get("extra", [])
    argv += request["playbooks"]
    cli = PlaybookCLI(argv)
    cli.parse()
    # As PlaybookCLI.run does: plugins and collections next to the playbooks.
    from ansible.plugins.loader import add_all_plugin_dirs
    from ansible.utils.collection_loader import AnsibleCollectionConfig
    directories = []
    for path in request["playbooks"]:
        directory = os.path.dirname(os.path.abspath(path))
        add_all_plugin_dirs(directory.encode())
        directories.append(directory.encode())
    AnsibleCollectionConfig.playbook_paths = directories
    loader, inventory, variable_manager = cli._play_prereqs()
    guard_lookups()

    mapper = Mapper(loader, inventory, variable_manager, request)
    for path in request["playbooks"]:
        # A playbook that doesn't load has tasks nobody can see, so nothing is safe to leave out
        # of it. Another playbook's tasks aren't run, so it only gets a warning.
        try:
            mapper.add_playbook(path)
        except Exception as error:
            if path == request.get("selected") or len(request["playbooks"]) == 1:
                raise RuntimeError("Couldn't load %s: %s" % (path, first_line(error)))
            warn("Couldn't load %s, so its tasks aren't included: %s" % (path, first_line(error)))
            mapper.playbooks = [p for p in mapper.playbooks if p["path"] != path]
            mapper.tasks = [t for t in mapper.tasks if t["playbook"] != path]
            mapper.handlers = [t for t in mapper.handlers if t["playbook"] != path]
    mapper.add_variable_definitions()
    removals, removed_set = whole_removals(request.get("changedFiles", []), loader)
    never_inert(request.get("changedFiles", []), mapper)
    result = {
        "playbooks": mapper.playbooks,
        "tasks": mapper.tasks,
        "handlers": mapper.handlers,
        "templates": mapper.templates,
        "variables": {name: sorted(refs) for name, refs in mapper.definitions.items()},
        "variableFiles": mapper.resolved_variable_files(),
        "roles": sorted(mapper.role_paths),
        "changedVariables": mapper.diff_variable_files(request.get("changedFiles", [])),
        "sameData": same_data(request.get("changedFiles", [])),
        "wholeRemovals": removals,
        "removedNames": removed_set,
        "removalPlaces": removal_places(request.get("changedFiles", []), removals),
        "warnings": warnings,
    }
    with open(OUTPUT, "w") as f:
        json.dump(result, f)


def first_line(error):
    text = str(error).strip()
    return text.splitlines()[0] if text else type(error).__name__


def guard_lookups():
    """Lets templating run only the lookups that just read data."""
    from ansible.plugins import loader as plugin_loader
    lookups = plugin_loader.lookup_loader
    original = lookups.get

    def get(name, *args, **kwargs):
        short = name.split(".")[-1] if name.startswith("ansible.builtin.") or "." not in name else name
        if short not in SAFE_LOOKUPS:
            raise RuntimeError("Ant Farm doesn't run the %s lookup while mapping tasks" % name)
        return original(name, *args, **kwargs)

    lookups.get = get


def trusted(value):
    """ansible-core 2.19 and later only template strings marked as trusted."""
    try:
        from ansible.template import trust_as_template
    except ImportError:
        return value
    return trust_as_template(value)


def load_trusted(loader, path):
    try:
        return loader.load_from_file(path, trusted_as_template=True)
    except TypeError:
        return loader.load_from_file(path)


# MARK: Jinja

_environment = None


def jinja():
    global _environment
    if _environment is None:
        import jinja2
        _environment = jinja2.Environment(extensions=["jinja2.ext.do", "jinja2.ext.loopcontrols"])
        # Finding variables compiles the template, which fails on filters and tests Jinja doesn't
        # know, such as Ansible's. Any name will do, since nothing runs.
        _environment.filters = AnyName(_environment.filters)
        _environment.tests = AnyName(_environment.tests)
    return _environment


class AnyName(dict):
    def __contains__(self, name):
        return True

    def __missing__(self, name):
        return _anything

    def get(self, name, default=None):
        return dict.get(self, name, _anything)


def _anything(*args, **kwargs):
    return None


def template_references(source):
    """Variables a template reads, plus attributes read through hostvars, and the lookups it calls."""
    from jinja2 import meta, nodes
    try:
        tree = jinja().parse(source)
    except Exception:
        return set(re.findall(r"[A-Za-z_][A-Za-z0-9_]*", source)), []
    names = set(meta.find_undeclared_variables(tree))
    # hostvars[host].name and hostvars[host]['name'] read another host's variable.
    if "hostvars" in names or "vars" in names:
        for node in tree.find_all((nodes.Getattr, nodes.Getitem)):
            if isinstance(node, nodes.Getattr):
                names.add(node.attr)
            elif isinstance(node.arg, nodes.Const) and isinstance(node.arg.value, str):
                names.add(node.arg.value)
    lookups = []
    for call in tree.find_all(nodes.Call):
        if isinstance(call.node, nodes.Name) and call.node.name in ("lookup", "query", "q") and call.args:
            kind = call.args[0]
            if isinstance(kind, nodes.Const) and isinstance(kind.value, str):
                lookups.append((kind.value.split(".")[-1], call.args[1:]))
                # lookup('vars', 'app_port') reads app_port.
                if kind.value.split(".")[-1] == "vars":
                    names |= {a.value for a in call.args[1:] if isinstance(a, nodes.Const) and isinstance(a.value, str)}
    return names, lookups


def expression_source(node):
    """A lookup argument as a source with {{ }} for its unknown parts, for pattern_for."""
    from jinja2 import nodes
    if isinstance(node, nodes.Const):
        return str(node.value)
    if isinstance(node, (nodes.Add, nodes.Concat)):
        parts = node.nodes if isinstance(node, nodes.Concat) else [node.left, node.right]
        return "".join(expression_source(p) for p in parts)
    if isinstance(node, nodes.Name):
        return "{{ %s }}" % node.name
    return "{{ x }}"


def lookup_files(value):
    """Regexes for the files lookups in a variable's value read. They match the end of a path,
    since where a variable is used decides where the lookup looks."""
    from jinja2 import nodes
    found = set()
    for text in strings(value):
        if "lookup(" not in text and "query(" not in text and "q(" not in text:
            continue
        _, lookups = template_references(text)
        for name, args in lookups:
            if name not in ("file", "template", "fileglob", "first_found", "unvault"):
                continue
            for arg in args:
                if isinstance(arg, (nodes.Const, nodes.Add, nodes.Concat, nodes.Name)):
                    expression = end_pattern(expression_source(arg), glob=name == "fileglob")
                    if expression:
                        found.add(expression)
                    elif isinstance(arg, nodes.Name):
                        # Such as lookup('file', cert_file): worked out from the variable's values later.
                        found.add(VARIABLE_FILE + arg.name)
                    else:
                        found.add(ANY_DATA_FILE)
                elif isinstance(arg, (nodes.List, nodes.Tuple)):
                    found |= lookup_files("{{ lookup('%s', %s) }}" % (name, ", ".join(
                        repr(i.value) for i in arg.items if isinstance(i, nodes.Const))))
                else:
                    found.add(ANY_DATA_FILE)
    return found


# Placeholders in lookup_files, replaced once every variable is known: a lookup whose name is
# one variable reads the files that variable names, and one whose name is all variables can
# read any file Ansible doesn't load as tasks, variables, or a playbook.
VARIABLE_FILE = "\0variable:"
ANY_DATA_FILE = "\0any"


def end_pattern(source, glob=False):
    """A regex for the end of the paths a file name with {{ }} parts could be, or None when
    it has no literal part to match."""
    # Only a leading ./ or ../, so .env keeps its dot.
    source = re.sub(r"^(\.\.?/)+", "", source)
    parts = re.split(r"(\{\{.*?\}\})", source)
    if not "".join(p for i, p in enumerate(parts) if i % 2 == 0).strip("/"):
        return None
    literal = (lambda p: fnmatch.translate(p)[4:-3].replace(".*", "[^/]*")) if glob else re.escape
    return "(^|/)" + "".join("[^/]*" if i % 2 else literal(p) for i, p in enumerate(parts)) + "$"


def expression_references(value, bare=False):
    """Variables read by every Jinja expression in a value. `bare` values, such as when:, are expressions without braces."""
    names = set()
    for text in strings(value):
        if bare and "{{" not in text and "{%" not in text:
            text = "{{ " + text + " }}"
        elif "{{" not in text and "{%" not in text:
            continue
        found, _ = template_references(text)
        names |= found
    return names


def strings(value):
    if isinstance(value, str):
        yield str(value)
    elif isinstance(value, dict):
        for key, item in value.items():
            if isinstance(key, str):
                yield from strings(key)
            yield from strings(item)
    elif isinstance(value, (list, tuple, set)):
        for item in value:
            yield from strings(item)


def plain(value):
    """Ansible's tagged strings and containers as plain JSON types."""
    if isinstance(value, str):
        return str(value)
    if isinstance(value, bool) or value is None:
        return value
    if isinstance(value, (int, float)):
        return value
    if isinstance(value, dict):
        return {str(k): plain(v) for k, v in value.items()}
    if isinstance(value, (list, tuple, set)):
        return [plain(v) for v in value]
    return str(value)


# MARK: YAML positions

class Positions:
    """Line ranges of the YAML mappings in a file, so a changed line can be traced to a task."""

    _cache = {}

    @classmethod
    def of(cls, path):
        if path not in cls._cache:
            cls._cache[path] = cls(path)
        return cls._cache[path]

    def __init__(self, path):
        import yaml
        self.items = {}  # start line -> Item
        self.root = None
        try:
            with open(path, encoding="utf-8") as f:
                self.root = yaml.compose(f, Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))
        except Exception:
            return
        self._walk(self.root, None, None)

    def _walk(self, node, parent, key):
        import yaml
        if isinstance(node, yaml.SequenceNode):
            for child in node.value:
                if isinstance(child, yaml.MappingNode):
                    item = Item(child, parent)
                    # The key whose list holds it: tasks:, block:, roles:, or None at the top.
                    item.list_key = key
                    self.items.setdefault(item.start, item)
                    self._walk(child, item, None)
                else:
                    self._walk(child, parent, key)
        elif isinstance(node, yaml.MappingNode):
            for name, value in node.value:
                self._walk(value, parent, getattr(name, "value", None))

    def item(self, line):
        return self.items.get(line)


class Item:
    def __init__(self, node, parent):
        import yaml
        self.node = node
        self.parent = parent
        self.list_key = None
        self.start = node.start_mark.line + 1
        self.end = end_line(node)
        self.keys = {}
        for key, value in node.value:
            if isinstance(key, yaml.ScalarNode):
                # An alias value is written earlier; the key ends on its own line.
                last = end_line(value) if value.start_mark.line >= key.start_mark.line else key.start_mark.line + 1
                self.keys[key.value] = (key.start_mark.line + 1, last, value)
        # Lines elsewhere that a YAML alias (*name, or <<: *name) brings into this mapping.
        self.extra = []
        seen = set()

        def walk(child):
            if id(child) in seen:
                return
            seen.add(id(child))
            line = child.start_mark.line + 1
            if line < self.start or line > self.end:
                self.extra.append([line, end_line(child)])
                return
            if isinstance(child, yaml.MappingNode):
                for k, v in child.value:
                    walk(k)
                    walk(v)
            elif isinstance(child, yaml.SequenceNode):
                for v in child.value:
                    walk(v)

        for key, value in node.value:
            walk(value)

    def key_range(self, name):
        entry = self.keys.get(name)
        return [entry[0], entry[1]] if entry else None

    def child_items(self, keys):
        import yaml
        ranges = []
        for name in keys:
            entry = self.keys.get(name)
            if entry and isinstance(entry[2], yaml.SequenceNode):
                ranges += [[c.start_mark.line + 1, end_line(c)] for c in entry[2].value]
        return ranges

    def header(self, child_keys):
        """Lines of this mapping's own keys, such as a block's when: or become:, and its first
        line, and the lines of its child keys themselves, since rescue: renamed always: changes
        when its tasks run. Blank and comment lines between its children aren't part of it."""
        ranges = [[self.start, self.start]] + [self.key_range(k) for k in self.keys if k not in child_keys] \
            + [[self.keys[k][0], self.keys[k][0]] for k in child_keys if k in self.keys and child_keys == BLOCK_KEYS]
        merged = []
        for r in sorted(ranges):
            if merged and r[0] <= merged[-1][1] + 1:
                merged[-1][1] = max(merged[-1][1], r[1])
            else:
                merged.append(list(r))
        return merged


def compose(path):
    import yaml
    with open(path, encoding="utf-8") as f:
        return yaml.compose(f, Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))


def text_lines(root):
    """Lines after the first of every scalar that spans lines: there a # or a blank line is data."""
    import yaml
    found, seen = set(), set()

    def walk(node):
        if id(node) in seen:
            return
        seen.add(id(node))
        if isinstance(node, yaml.ScalarNode):
            if node.end_mark.line > node.start_mark.line:
                found.update(range(node.start_mark.line + 2, end_line(node) + 1))
        elif isinstance(node, yaml.MappingNode):
            for key, value in node.value:
                walk(key)
                walk(value)
        elif isinstance(node, yaml.SequenceNode):
            for value in node.value:
                walk(value)

    if root is not None:
        walk(root)
    return found


def same_data(changed):
    """Changed YAML files whose data didn't change: only comments, blank lines, or layout."""
    same = []
    for entry in changed:
        path, old = entry["path"], entry.get("old")
        if not old or not path.endswith((".yml", ".yaml")) or not os.path.exists(path):
            continue
        try:
            if node_value(compose(path), typed=True) == node_value(compose(old), typed=True):
                same.append(os.path.realpath(path))
        except Exception:
            continue
    return same


def whole_removals(changed, loader):
    """For each file, where hunks removed only whole tasks or role entries (by their new-side
    position), and the names those tasks registered or set. Removing a task changes nothing
    on servers that are up to date, so its neighbors don't need to run, but the tasks that
    read what it set do."""
    import yaml
    result = {}
    names = {}
    for entry in changed:
        old = entry.get("old")
        if not old or not entry.get("removed"):
            continue
        try:
            root = compose(old)
            with open(old, encoding="utf-8") as f:
                lines = f.read().splitlines()
        except Exception:
            continue
        items = []  # (start, end, node)

        def add_items(sequence, kind):
            if isinstance(sequence, yaml.SequenceNode):
                for child in sequence.value:
                    items.append((child.start_mark.line + 1, end_line(child), child))
                    walk(child, kind)

        def walk(node, kind):
            # Plays hold task lists and roles; tasks hold blocks; role entries hold neither.
            if not isinstance(node, yaml.MappingNode) or kind == "role":
                return
            for key, value in node.value:
                key = getattr(key, "value", None)
                if kind == "play" and key in ("tasks", "pre_tasks", "post_tasks", "handlers"):
                    add_items(value, "task")
                elif kind == "play" and key == "roles":
                    add_items(value, "role")
                elif kind == "task" and key in BLOCK_KEYS:
                    add_items(value, "task")

        if isinstance(root, yaml.SequenceNode):
            for child in root.value:
                items.append((child.start_mark.line + 1, end_line(child), child))
                is_play = isinstance(child, yaml.MappingNode) and any(
                    getattr(k, "value", None) in ("hosts", "import_playbook", "ansible.builtin.import_playbook")
                    for k, _ in child.value)
                walk(child, "play" if is_play else "task")
        elif isinstance(root, yaml.MappingNode):
            for key, value in root.value:
                if getattr(key, "value", None) == "dependencies":
                    add_items(value, "role")
        positions = []
        produced = set()
        in_text = text_lines(root)
        for start, end, position, *rest in entry["removed"]:
            inside = [(a, b, node) for a, b, node in items if start <= a and b <= end]
            significant = [n for n in range(start, end + 1)
                           if n <= len(lines) and (n in in_text or lines[n - 1].strip() and not lines[n - 1].strip().startswith("#"))]
            if not significant or not all(any(a <= n <= b for a, b, _ in inside) for n in significant):
                continue
            found = set()
            for _, _, node in inside:
                found_here = removed_names(node, entry["path"], loader)
                if found_here is None:
                    found = None
                    break
                found |= found_here
            if found is None:
                # What it set can't be worked out, so treat the lines around it as changed.
                continue
            positions.append(position)
            produced |= found
        if positions:
            path = os.path.realpath(entry["path"])
            result[path] = positions
            if produced:
                names[path] = sorted(produced)
    return result, names


def never_inert(changed, mapper):
    """Taking never off a task, play, or import makes a full run run it, so in a file that had
    a never tag, tags: lines count as changes, for the play's or import's tasks too."""
    files = set()
    for entry in changed:
        old = entry.get("old")
        try:
            with open(old, encoding="utf-8", errors="replace") as f:
                if re.search(r"\bnever\b", f.read()):
                    files.add(os.path.realpath(entry["path"]))
        except (OSError, TypeError):
            continue
    for task in mapper.tasks:
        for item in task["spans"]:
            if item["file"] in files:
                item["inert"] = []
    for entry in mapper.playbooks:
        owners = [(p["header"]["file"], p.get("tagsRange"), [p["index"]]) for p in entry["plays"] if p["header"]]
        owners += [(i["span"]["file"], i.get("tagsRange"), i["plays"]) for i in entry.get("imports", [])]
        for file, tags, plays in owners:
            if file not in files or not tags:
                continue
            for task in mapper.tasks:
                if task["playbook"] == entry["path"] and task["play"] in plays:
                    task["spans"].append({"file": file, "ranges": [tags], "inert": []})


def removal_places(changed, whole):
    """Where in the new file each removal that isn't a whole task belongs, worked out from the
    old file's structure: the line of the key the removed lines were part of, as [line, 0],
    which counts unless the key is inert; or, when the whole key went, the first line of its
    mapping, as [line, 1], which always counts. Removals outside any mapping are left out, so
    the lines on either side of them count."""
    import yaml
    result = {}
    for entry in changed:
        old, hunks = entry.get("old"), entry.get("hunks") or []
        if not old or not entry.get("removed") or not old.endswith((".yml", ".yaml")) and not entry["path"].endswith((".yml", ".yaml")):
            continue
        positions = Positions(old)
        if positions.root is None:
            continue
        try:
            with open(old, encoding="utf-8") as f:
                lines = f.read().splitlines()
        except Exception:
            continue
        def new_line(line):
            for start, count, new_start, new_count in hunks:
                # A line that was rewritten keeps its place when the hunk still has a line for it.
                if count and start <= line < start + count:
                    return new_start + (line - start) if line - start < new_count else None
            shift = 0
            for start, count, _, new_count in hunks:
                if (start < line) if count == 0 else (start + count - 1 < line):
                    shift += new_count - count
            return line + shift

        items = sorted(positions.items.values(), key=lambda i: i.start)
        new_items = sorted(Positions.of(os.path.realpath(entry["path"])).items.values(), key=lambda i: i.start)

        def new_item_start(line):
            inside = [i.start for i in new_items if line is not None and i.start <= line <= i.end]
            return inside[-1] if inside else None

        in_text = text_lines(positions.root)
        skipped = set(whole.get(os.path.realpath(entry["path"]), []))
        places = {}
        for start, end, position, *rest in entry["removed"]:
            if position in skipped:
                continue
            found = []
            for line in range(start, end + 1):
                text = lines[line - 1].strip() if line <= len(lines) else ""
                # An item whose first line this hunk took: when its remaining lines are now under
                # an item that starts somewhere else, they count wherever they are.
                for lost in (i for i in items if i.start == line):
                    kept = [n for n in range(lost.start, lost.end + 1)
                            if not any(c and s <= n < s + c for s, c, _, _ in hunks)]
                    if kept and new_item_start(new_line(kept[0])) != new_line(lost.start):
                        for n in kept:
                            if [new_line(n), 1] not in found:
                                found.append([new_line(n), 1])
                if (not text or text.startswith("#")) and line not in in_text:
                    continue
                inside = [i for i in items if i.start <= line <= i.end]
                item = inside[-1] if inside else None
                while item is not None and new_line(item.start) is None:
                    item = item.parent
                key = next((k for k, (a, b, _) in item.keys.items() if a <= line <= b), None) if item else None
                if item is None or key in PLAY_CHILDREN + BLOCK_KEYS:
                    # Outside any mapping, or part of a child that lost its first line, so the
                    # structure changed: the lines on either side count.
                    added = rest[0] if rest else 0
                    for near in ([position, position + 1] if not added else [position - 1, position + added]):
                        if near >= 1 and [near, 1] not in found:
                            found.append([near, 1])
                    continue
                removed_text = "\n".join(lines[start - 1:end])
                is_play = "hosts" in item.keys or any(k.split(".")[-1] == "import_playbook" for k in item.keys)
                if key == "tags" and is_play and new_line(item.keys[key][0]) is not None:
                    # A play's or import's tags: never_inert gives its tasks the new tags line.
                    if [new_line(item.keys[key][0]), 0] not in found:
                        found.append([new_line(item.keys[key][0]), 0])
                    continue
                if key is not None and new_line(item.keys[key][0]) is not None and item.keys[key][0] not in range(start, end + 1):
                    place = [new_line(item.keys[key][0]), 0]
                    if key == "tags" and re.search(r"\bnever\b", removed_text):
                        place[1] = 1
                elif key in INERT_KEYS and item.list_key in TASK_LISTS and not re.search(r"\bnever\b", removed_text):
                    # A task's, block's, play's, or role entry's name or tags; in a loop item or
                    # module argument, name: is data.
                    continue
                elif key == "vars" and is_play:
                    # A play's variables: the names are compared instead.
                    continue
                else:
                    place = [new_line(item.start), 1]
                if place[0] is not None and place not in found:
                    found.append(place)
            places[str(position)] = found
            # A removed end_play or end_host: every task after it may now run.
            if any(isinstance(i.node, yaml.MappingNode) and any(str(node_value(v)).strip() in END_METAS
                                                              for k, v in i.node.value if getattr(k, "value", "").split(".")[-1] == "meta")
                   for i in items if start <= i.start <= end):
                places.setdefault("gates", []).append([position, 1])
        if places:
            result[os.path.realpath(entry["path"])] = places
    return result


def removed_names(node, path, loader):
    """Names a removed task registers or sets, or None when they can't be worked out."""
    data = node_value(node)
    if not isinstance(data, dict):
        return set()
    names = set()
    register = data.get("register")
    if isinstance(register, str):
        names.add(register)
    elif isinstance(register, dict):
        names |= {str(n) for n in register}
    for key, value in data.items():
        module = key.split(".")[-1]
        if module == "meta" and str(value).strip() in END_METAS:
            # Removing it lets later tasks run where they didn't; see removal_places.
            return None
        if module == "set_fact":
            if isinstance(value, dict):
                names |= {str(n) for n in value if n != "cacheable"}
            elif isinstance(value, str):
                names |= set(re.findall(r"(?:^|\s)([A-Za-z_][A-Za-z0-9_]*)=", value)) - {"cacheable"}
            else:
                return None
        elif module == "include_vars":
            if isinstance(value, dict) and isinstance(value.get("name"), str):
                names.add(value["name"])
                continue
            file = value.get("file") if isinstance(value, dict) else value
            loaded = included_vars_names(file, path, loader)
            if loaded is None:
                return None
            names |= loaded
    return names


def included_vars_names(file, path, loader):
    """The names in a vars file a removed include_vars named, found the way Ansible looks:
    beside the task file, in its role's vars, or in a vars folder beside it."""
    if not isinstance(file, str) or not file or "{{" in file:
        return None
    folder = os.path.dirname(os.path.realpath(path))
    candidates = [file] if os.path.isabs(file) else [
        os.path.join(folder, file), os.path.join(folder, "vars", file),
        os.path.join(os.path.dirname(folder), "vars", file), os.path.join(os.getcwd(), file),
    ]
    for candidate in candidates:
        if os.path.isfile(candidate):
            try:
                data = loader.load_from_file(candidate)
            except Exception:
                return None
            return {str(n) for n in data} if isinstance(data, dict) else set()
    return None


def playbook_imports(path, entry):
    """Each import_playbook line in a playbook and the playbooks it imports: its lines, other
    than vars:, name:, and tags:, and the plays it brings in, which a change there affects whole."""
    import yaml

    def imports_in(file):
        positions = Positions.of(file)
        found = []
        if isinstance(positions.root, yaml.SequenceNode):
            for child in positions.root.value:
                item = positions.item(child.start_mark.line + 1)
                key = next((k for k in (item.keys if item else {}) if k.split(".")[-1] == "import_playbook"), None)
                if key is None:
                    continue
                value = item.keys[key][2]
                target = None
                if isinstance(value, yaml.ScalarNode) and "{{" not in value.value:
                    target = os.path.realpath(os.path.join(os.path.dirname(file), value.value))
                found.append((target, item))
        return found

    def plays_from(file, depth):
        plays = [p["index"] for p in entry["plays"] if p["header"] and p["header"]["file"] == file]
        for target, _ in imports_in(file) if depth < 10 else []:
            if target:
                plays += plays_from(target, depth + 1)
        return plays

    result = []
    queue, seen = [path], set()
    while queue:
        file = queue.pop()
        if file in seen or not os.path.exists(file):
            continue
        seen.add(file)
        for target, item in imports_in(file):
            # An import whose name is worked out at run time may bring in any play.
            plays = plays_from(target, 0) if target else [p["index"] for p in entry["plays"]]
            result.append({"span": span(file, item, inert=INERT_KEYS + ("vars",)), "plays": sorted(set(plays)),
                           "tagsRange": item.key_range("tags")})
            if target:
                queue.append(target)
    return result


def play_vars_changes(path, old):
    """Names whose values differ between the old and new vars: of each item in a playbook,
    matched by position: plays and import_playbook lines."""
    import yaml

    def plays(file):
        if not file or not os.path.exists(file):
            return []
        try:
            root = compose(file)
        except Exception:
            return []
        result = []
        for item in root.value if isinstance(root, yaml.SequenceNode) else []:
            data = node_value(item, typed=True) if isinstance(item, yaml.MappingNode) else {}
            found = data.get("vars") if isinstance(data, dict) else None
            if isinstance(found, list):
                # vars: as a list of mappings.
                merged = {}
                for part in found:
                    if isinstance(part, dict):
                        merged.update(part)
                found = merged
            result.append(found if isinstance(found, dict) else {})
        return result

    before, after = plays(old), plays(path)
    names = set()
    for index in range(max(len(before), len(after))):
        names |= changed_names(before[index] if index < len(before) else {}, after[index] if index < len(after) else {})
    return names


def role_entries(path, is_meta):
    """Role entries in a meta/main.yml or playbook, by where they are and which role they name."""
    import yaml
    if not path or not os.path.exists(path):
        return {}
    try:
        with open(path, encoding="utf-8") as f:
            root = yaml.compose(f, Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))
    except Exception:
        return {}
    lists = []
    if is_meta and isinstance(root, yaml.MappingNode):
        lists = [(0, v) for k, v in root.value if getattr(k, "value", None) == "dependencies"]
    elif isinstance(root, yaml.SequenceNode):
        for index, play in enumerate(root.value):
            if isinstance(play, yaml.MappingNode):
                lists += [(index, v) for k, v in play.value if getattr(k, "value", None) == "roles"]
    entries = {}
    for index, sequence in lists:
        if not isinstance(sequence, yaml.SequenceNode):
            continue
        counts = {}
        for node in sequence.value:
            value = node_value(node)
            name = value if isinstance(value, str) else (value.get("role") or value.get("name")) if isinstance(value, dict) else None
            counts[name] = counts.get(name, 0) + 1
            entries[(index, str(name), counts[name])] = node
    return entries


def node_value(node, typed=False):
    """A YAML node as plain data, with tagged values such as !vault as their text. `typed`
    keeps each scalar's type, so 644 and "644", or no and "no", differ."""
    import yaml
    if isinstance(node, yaml.MappingNode):
        return {str(node_value(k)): node_value(v, typed) for k, v in node.value}
    if isinstance(node, yaml.SequenceNode):
        return [node_value(v, typed) for v in node.value]
    return (node.tag, node.value) if typed else node.value


def end_line(node):
    """The last line a node's own text is on. A block collection's end mark is where the next token
    starts, so its end is the end of its last child."""
    import yaml
    if isinstance(node, yaml.MappingNode) and node.value and node.flow_style is not True:
        key, value = node.value[-1]
        # A value that's an alias (*name) is the anchored node, written earlier: the mapping
        # ends on the key's line.
        if value.start_mark.line < key.start_mark.line:
            return key.start_mark.line + 1
        return end_line(value)
    if isinstance(node, yaml.SequenceNode) and node.value and node.flow_style is not True:
        return max(end_line(node.value[-1]), node.start_mark.line + 1)
    mark = node.end_mark
    return mark.line if mark.column == 0 and mark.line > node.start_mark.line else mark.line + 1


def subtract(span, holes):
    result = []
    start = span[0]
    for hole in sorted(holes):
        if hole[0] > start:
            result.append([start, min(hole[0] - 1, span[1])])
        start = max(start, hole[1] + 1)
    if start <= span[1]:
        result.append([start, span[1]])
    return result


BLOCK_KEYS = ("block", "rescue", "always")
END_METAS = ("end_play", "end_host", "end_batch", "end_role")
# end_role ends only its role, but the gate covers the rest of the play, which is safe.
# Keys whose lists hold tasks, plays' children, or role entries; None is a file's top level.
TASK_LISTS = (None, "tasks", "pre_tasks", "post_tasks", "handlers", "block", "rescue", "always", "roles", "dependencies")
PLAY_CHILDREN = ("tasks", "pre_tasks", "post_tasks", "handlers", "roles")


def block_keywords():
    from ansible.playbook.block import Block
    return set(Block.fattributes) - set(BLOCK_KEYS) - {"name", "tags", "vars", "notify"}
# Keys that don't change what a task does on a host.
INERT_KEYS = ("tags", "name")


def position(obj):
    path = obj.get_path() if hasattr(obj, "get_path") else ""
    if not path or ":" not in path:
        return None, None
    file, _, line = path.rpartition(":")
    try:
        return os.path.realpath(file), int(line)
    except ValueError:
        return os.path.realpath(file), None


def span(file, item, ranges=None, inert=()):
    """A range of lines that, when changed, means the task changed. Changes only to `inert` keys don't count."""
    ranges = ranges if ranges is not None else [[item.start, item.end]] + getattr(item, "extra", [])
    # Only lines that hold nothing but inert keys: in `{ role: x, tags: [y], port: 1 }` the
    # one line also holds other keys, so a change there counts.
    busy = [r for k, r in ((k, item.key_range(k)) for k in item.keys) if r and k not in inert]
    quiet = []
    for r in (item.key_range(k) for k in inert):
        if r:
            quiet += subtract(r, busy)
    return {"file": file, "ranges": ranges, "inert": quiet}


# MARK: Mapping

class Mapper:
    def __init__(self, loader, inventory, variable_manager, request):
        self.loader = loader
        self.inventory = inventory
        self.variable_manager = variable_manager
        self.request = request
        self.playbooks = []
        self.tasks = []
        self.handlers = []
        self.templates = {}
        self.definitions = {}
        self.variable_files = {}
        self.role_paths = set()
        self.var_files = set()
        self._vars_cache = {}
        self._including = []
        self.values = {}
        self.grouped_hosts = set()
        self.vars_file_names = {}
        self._ids = -1
        self.play_files = set()
        self.template_lookups = {}
        # Names earlier tasks register or set: a file name that reads one isn't known until it runs.
        self.produced = set()
        # -e @file loads a vars file.
        extra = request.get("extra", [])
        for i, arg in enumerate(extra):
            value = None
            if arg in ("-e", "--extra-vars") and i + 1 < len(extra):
                value = extra[i + 1]
            elif arg.startswith("--extra-vars="):
                value = arg.split("=", 1)[1]
            elif arg.startswith("-e") and len(arg) > 2:
                value = arg[2:]
            if value and value.startswith("@"):
                self.var_files.add(os.path.realpath(value[1:]))

    def define(self, name, value):
        refs = self.definitions.setdefault(str(name), set())
        refs |= expression_references(value)
        # Its values, for a lookup that reads the file a variable names. None is one that isn't a name.
        self.values.setdefault(str(name), set()).add(str(value) if isinstance(value, str) else None)
        files = lookup_files(value)
        if files:
            self.variable_files.setdefault(str(name), set()).update(files)
        # lookup('template', 'motd.j2') reads what motd.j2 reads; worked out in add_variable_definitions.
        for text in strings(value):
            if "lookup(" in text or "query(" in text:
                for kind, args in template_references(text)[1]:
                    if kind == "template":
                        self.template_lookups.setdefault(str(name), set()).update(
                            a.value for a in args if isinstance(getattr(a, "value", None), str))

    def resolved_variable_files(self):
        """variable_files with each placeholder from lookup_files replaced by regexes."""
        loaded = set(self.var_files) | {os.path.realpath(p) for p in self.request["playbooks"]}
        for record in self.tasks + self.handlers:
            loaded |= {s["file"] for s in record["spans"]}
        any_file = "^(?!(%s)$)(?!.*/(tasks|handlers|vars|defaults|meta|group_vars|host_vars)/)" % "|".join(
            re.escape(p) for p in sorted(loaded))

        def resolve(pattern, seen):
            if not pattern.startswith(VARIABLE_FILE):
                return {any_file} if pattern == ANY_DATA_FILE else {pattern}
            name = pattern[len(VARIABLE_FILE):]
            values = self.values.get(name)
            if name in seen or not values or None in values:
                return {any_file}
            found = set()
            for value in values:
                whole = re.fullmatch(r"\{\{\s*([A-Za-z_][A-Za-z0-9_]*)\s*\}\}", value.strip())
                if whole:
                    found |= resolve(VARIABLE_FILE + whole.group(1), seen | {name})
                else:
                    found.add(end_pattern(value) or any_file)
            return found

        return {name: sorted(set().union(*(resolve(p, set()) for p in files)))
                for name, files in self.variable_files.items()}

    # Plays

    def add_playbook(self, path):
        from ansible.playbook import Playbook
        playbook = Playbook.load(path, variable_manager=self.variable_manager, loader=self.loader)
        entry = {"path": path, "plays": []}
        self.playbooks.append(entry)
        for play in playbook.get_plays():
            index = len(entry["plays"])
            self.add_play(path, index, play, entry)
        entry["imports"] = playbook_imports(os.path.realpath(path), entry)

    def add_play(self, playbook, index, play, entry):
        import yaml
        from ansible.template import Templar
        all_vars = self.variable_manager.get_vars(play=play)
        templar = Templar(loader=self.loader, variables=all_vars)
        try:
            play.post_validate(templar)
        except Exception as error:
            warn("Couldn't read play “%s”: %s" % (play.get_name(), first_line(error)))
        try:
            hosts = sorted(h.name for h in self.inventory.get_hosts(play.hosts))
        except Exception:
            hosts = []
        # A play on a group that group_by or add_host makes at run time has no hosts in the
        # inventory, but runs on the hosts the earlier plays group.
        dynamic = not hosts and bool(self.grouped_hosts)
        if dynamic:
            hosts = sorted(self.grouped_hosts)
        file, line = position(play)
        header = None
        variables = {}
        if file:
            self.play_files.add(file)
        if file and line:
            item = Positions.of(file).item(line)
            if item:
                header = span(file, item, item.header(PLAY_CHILDREN), INERT_KEYS + ("vars",))
                vars_entry = item.keys.get("vars")
                # vars: written as a list (ansible-core 2.15 to 2.17 accept it) has no lines to map.
                if vars_entry is not None and isinstance(vars_entry[2], yaml.MappingNode):
                    for key, value in vars_entry[2].value:
                        variables[str(key.value)] = [key.start_mark.line + 1, end_line(value)]
        for name, value in (play.vars or {}).items():
            self.define(name, value)
        for vars_file in play.vars_files or []:
            for candidate in vars_file if isinstance(vars_file, list) else [vars_file]:
                self.add_vars_files(play, candidate, hosts)
        play_tags = sorted(str(t) for t in (play.tags or []))
        # Whether the play gathers facts itself, which it does whatever tags a run picks. A
        # templated value counts as no.
        from ansible import constants as C
        from ansible.module_utils.parsing.convert_bool import boolean
        gather = play.gather_facts
        if gather is None:
            gather = C.DEFAULT_GATHERING != "explicit"
        elif isinstance(gather, str):
            gather = "{{" not in gather and boolean(gather, strict=False)
        entry["plays"].append({
            "index": index,
            "name": play.get_name(),
            "hosts": hosts,
            "tags": play_tags,
            "header": header,
            "variables": variables,
            "dynamicHosts": dynamic,
            "gathersFacts": bool(gather),
            "tagsRange": item.key_range("tags") if file and line and item else None,
        })
        context = PlayContext(playbook, index, play, play_tags, hosts)
        # Play keywords such as environment: and become_user: apply to every task in the play.
        if isinstance(play._ds, dict):
            for key, value in play._ds.items():
                if key in PLAY_CHILDREN or key in ("vars", "vars_files", "vars_prompt", "name", "tags"):
                    continue
                context.reads |= expression_references(value)
        entry["plays"][-1]["reads"] = sorted(context.reads)

        for role in play.get_roles():
            for each in [role] + list(role.get_all_dependencies()):
                self.role_paths.add(os.path.realpath(each._role_path))
        for block in play.compile():
            self.walk(block, context, handler=False)
        for block in play.compile_roles_handlers() + (play.handlers or []):
            self.walk(block, context, handler=True)

    def walk(self, block, context, handler, included_by=None):
        from ansible.playbook.block import Block
        for section in (block.block, block.rescue, block.always):
            for task in section or []:
                if isinstance(task, Block):
                    self.walk(task, context, handler, included_by)
                else:
                    self.add_task(task, context, handler, included_by)

    def add_vars_files(self, play, candidate, hosts):
        """The files a vars_files entry names, for every host. One whose name can't be worked
        out, such as one named from facts, may be any file its name could match."""
        from ansible.template import Templar
        if not isinstance(candidate, str):
            return
        unknown = False
        for host in (hosts[:MAX_HOSTS] if "{{" in candidate else []) or [None]:
            try:
                host_object = self.inventory.get_host(host) if host else None
                variables = self.variable_manager.get_vars(play=play, host=host_object)
                name = Templar(loader=self.loader, variables=variables).template(trusted(candidate))
                # As Ansible looks: beside the play, and in vars/ there.
                found = self.loader.path_dwim_relative_stack(play.get_search_path(), "vars", name)
            except Exception:
                unknown = True
                continue
            if found and os.path.isfile(found):
                self.var_files.add(os.path.realpath(found))
            else:
                unknown = True
        if (unknown or len(hosts) > MAX_HOSTS) and "{{" in candidate:
            bases = play.get_search_path() or [self.loader.get_basedir()]
            regexes = [re.compile(p) for p in pattern_for(bases, "", candidate, subs=["", "vars"])]
            for base in bases:
                for path in walk_files(base):
                    if path.endswith((".yml", ".yaml", ".json")) and any(r.match(path) for r in regexes):
                        self.var_files.add(path)

    def add_task(self, task, context, handler, included_by):
        import ansible.constants as C
        # end_play and end_host decide whether every later task in the play runs, so they're
        # mapped as tasks: what their conditions read, and their lines, count for the tasks after
        # them, and those tasks need them to run, since tags apply to them.
        is_gate = task.action in C._ACTION_META and not handler \
            and str((task.args or {}).get("_raw_params", "")).strip() in END_METAS
        if task.action in C._ACTION_META and not is_gate:
            return
        module = task.action.split(".")[-1]
        if module in ("group_by", "add_host"):
            self.grouped_hosts |= set(context.hosts)
        file, line = position(task)
        if not file:
            return
        if task._role is not None:
            self.role_paths.add(os.path.realpath(task._role._role_path))

        self._entry_reads = set()
        self._ids += 1
        own = self.spans(task, file, line, context, handler)
        spans = own + ([] if handler else list(context.gate_spans))
        record = {
            "id": self._ids,
            "playbook": context.playbook,
            "play": context.index,
            "name": task.get_name(),
            "action": str(task.action),
            "role": task._role.get_name() if task._role is not None else None,
            "roleDir": os.path.realpath(task._role._role_path) if task._role is not None else None,
            "file": file,
            "line": line,
            "spans": spans,
            "tags": sorted(set(str(t) for t in (task.tags or [])) | set(context.tags)),
            "reads": [],
            "conditionReads": [],
            "registers": [],
            "sets": [],
            "files": [],
            "patterns": [],
            "unresolved": [],
            "includedBy": included_by,
            "gatedBy": [] if handler else list(context.gate_ids),
            "notify": [str(n) for n in (task.notify or [])] if not handler else [],
        }

        reads = expression_references(task._ds if isinstance(task._ds, dict) else {})
        conditions = set()
        for attr in ("when", "changed_when", "failed_when", "until"):
            value = getattr(task, attr, None)
            if value:
                found = expression_references(value, bare=True)
                reads |= found
                if attr == "when":
                    conditions |= found
        # Arguments that are expressions without braces.
        args = task.args or {}
        bare = {"assert": ("that",), "debug": ("var",)}.get(task.action.split(".")[-1], ())
        for key in bare:
            reads |= expression_references(args.get(key), bare=True)
        # The play's own keywords are reported with the play: they need the whole play.
        reads |= self.parent_reads(task) | self._entry_reads | context.gate
        if task.register:
            # A name, or in ansible-core 2.22 and later, a mapping of names to what they hold.
            names = task.register.keys() if isinstance(task.register, dict) else [task.register]
            record["registers"] += [str(name) for name in names]
        module = task.action.split(".")[-1]
        if module == "set_fact":
            for name, value in (task.args or {}).items():
                if name != "cacheable":
                    record["sets"].append(str(name))
                    self.define(name, value)
        elif module == "include_vars":
            record["sets"] += self.include_vars_names(task, context, record)
        elif module in ("setup", "gather_facts"):
            # The ansible_* names facts inject, and ansible_facts.
            record["sets"] += ["ansible_facts", "ansible_*"]
        elif module.endswith("_facts"):
            # Such as ansible_facts.packages from package_facts.
            record["sets"].append("ansible_facts")
        for name, value in (task.vars or {}).items():
            self.define(name, value)

        self.resolve_files(task, context, record, reads)
        self.produced |= set(record["registers"]) | set(record["sets"])
        record["reads"] = sorted(reads)
        record["conditionReads"] = sorted(conditions)
        record["factGated"] = any(n.startswith("ansible_") and n not in NOT_FACTS for n in conditions)

        if handler:
            record["listen"] = [str(n) for n in (task.listen or [])]
            record["handlerName"] = str(task.name or "")
            self.handlers.append(record)
            return
        self.tasks.append(record)
        if is_gate:
            context.gate_ids.append(record["id"])
            context.gate_spans += own
            context.gate |= set(record["reads"])
            return

        if task.action in tuple(C._ACTION_INCLUDE_TASKS) + tuple(C._ACTION_INCLUDE_ROLE) + tuple(getattr(C, "_ACTION_INCLUDE", ())):
            self.expand_include(task, context, record)

    def include_vars_names(self, task, context, record):
        """The variables an include_vars task loads, for every host, and the files it loads them from."""
        args = task.args or {}
        raw = args.get("file") or args.get("_raw_params") or args.get("dir")
        if not isinstance(raw, str) or not raw:
            return ["*"]
        # With name:, everything it loads is under that one name.
        under = args.get("name") if isinstance(args.get("name"), str) else None
        names = set()
        unknown = False
        search = task.get_search_path()
        for host in context.hosts[:MAX_HOSTS] or [None]:
            try:
                templar, _ = self.templar(task, context, host)
                value = templar.template(trusted(raw))
            except Exception:
                value = None
            path = self.find(search, "vars", value) if isinstance(value, str) else None
            if not path:
                unknown = True
                continue
            for file in walk_files(path) if path.endswith("/") else [path]:
                self.var_files.add(file)
                if file not in record["files"]:
                    record["files"].append(file)
                try:
                    data = self.loader.load_from_file(file)
                except Exception:
                    unknown = True
                    continue
                if isinstance(data, dict):
                    names |= {str(n) for n in data}
                    for name, value in data.items():
                        self.define(name, value)
        if unknown or (len(context.hosts) > MAX_HOSTS and "{{" in raw):
            # Unknown file: it sets what any vars file it could name defines. Only vars folders,
            # so the pattern never matches the task files themselves.
            patterns = pattern_for(search, "vars", raw, subs=["vars"])
            record["patterns"] = sorted(set(record["patterns"]) | patterns)
            matched = self.matching_files(search, patterns, subs=("vars",))
            for file in matched:
                self.var_files.add(file)
                try:
                    data = self.loader.load_from_file(file)
                except Exception:
                    # Such as a vaulted file without the password: it may set anything.
                    names.add("*")
                    continue
                if isinstance(data, dict):
                    names |= {str(n) for n in data}
            if not matched:
                # Nothing it could load is known, so it may set anything later tasks read.
                names.add("*")
        if under:
            # What changes in its files changes that name; see diff_vars.
            for file in record["files"]:
                self.vars_file_names.setdefault(file, set()).add(under)
            self.define(under, {})
            return [under]
        return sorted(names)

    def parent_reads(self, task):
        """Variables read where the task is included or imported: blocks, imports, and role entries."""
        names = set()
        parent = task._parent
        while parent is not None:
            ds = getattr(parent, "_ds", None)
            if isinstance(ds, dict):
                names |= expression_references({k: v for k, v in ds.items() if k not in BLOCK_KEYS})
                # A bare when: on a dynamic include reaches its tasks only through here.
                names |= expression_references(ds.get("when"), bare=True)
            parent = getattr(parent, "_parent", None)
        # Role params are variables for the role's tasks; they matter only where read.
        for chain_role in (task._parent.get_dep_chain() or []) if task._parent is not None else []:
            for name, value in (getattr(chain_role, "_role_params", {}) or {}).items():
                self.define(name, value)
        return names

    def entry_reads(self, item):
        """Variables a role entry (in roles: or meta dependencies) makes every task in the role
        read: its when: and keywords such as become_user:. Its vars: and params define variables."""
        import yaml
        names = set()
        if not isinstance(getattr(item, "node", None), yaml.MappingNode):
            return names
        data = node_value(item.node)
        keywords = block_keywords()
        for key, value in data.items():
            if key in ("role", "name", "tags"):
                continue
            if key == "when":
                names |= expression_references(value, bare=True)
            elif key == "vars" and isinstance(value, dict):
                for name, defined in value.items():
                    self.define(name, defined)
            elif key in keywords:
                names |= expression_references(value)
            else:
                self.define(key, value)
        return names

    def spans(self, task, file, line, context, handler):
        """Every place a change makes this task do something different."""
        result = []
        positions = Positions.of(file)
        item = positions.item(line)
        if item:
            result.append(span(file, item, inert=() if handler else INERT_KEYS))
            parent = item.parent
            while parent is not None:
                if "block" in parent.keys:
                    result.append(span(file, parent, parent.header(BLOCK_KEYS), INERT_KEYS))
                parent = parent.parent
        # import_tasks and include_tasks lines in other files.
        parent = task._parent
        while parent is not None:
            if parent.__class__.__name__ in ("TaskInclude", "IncludeRole"):
                pfile, pline = position(parent)
                if pfile and pline:
                    pitem = Positions.of(pfile).item(pline)
                    if pitem:
                        result.append(span(pfile, pitem, inert=INERT_KEYS))
                        ancestor = pitem.parent
                        while ancestor is not None:
                            if "block" in ancestor.keys:
                                result.append(span(pfile, ancestor, ancestor.header(BLOCK_KEYS), INERT_KEYS))
                            ancestor = ancestor.parent
            parent = getattr(parent, "_parent", None)
        # Role entries: the play's roles: list and each role's meta dependencies.
        chain = task._parent.get_dep_chain() if task._parent is not None else None
        if chain:
            for depth, role in enumerate(chain):
                name = role.get_name()
                if depth == 0:
                    pfile, pline = context.roles_entry_location()
                    entries = context.role_entries(name)
                else:
                    meta = os.path.join(chain[depth - 1]._role_path, "meta", "main.yml")
                    if not os.path.exists(meta):
                        meta = os.path.join(chain[depth - 1]._role_path, "meta", "main.yaml")
                    entries = meta_entries(meta, name)
                    pfile = os.path.realpath(meta)
                for entry in entries:
                    result.append(span(pfile, entry, inert=("tags",)))
                    self._entry_reads |= self.entry_reads(entry)
        return result

    # Files and loops

    def resolve_files(self, task, context, record, reads):
        args = task.args or {}
        module = task.action.split(".")[-1]
        sources = []
        # remote_src=no in key=value form is the string "no". One worked out at run time may be local.
        from ansible.module_utils.parsing.convert_bool import boolean
        remote_src = args.get("remote_src")
        remote = False if isinstance(remote_src, str) and "{{" in remote_src else boolean(remote_src or False, strict=False)
        if module in LOCAL_SOURCES and not remote:
            for key in LOCAL_SOURCES[module]:
                value = args.get(key)
                if isinstance(value, str) and value:
                    sources.append(value.split()[0] if key in ("_raw_params", "cmd") else value)
                    break
        # Lookups anywhere in the task, such as in loop: or environment:, and in the blocks and
        # includes around it, such as a block's vars:.
        sources_ds = [args, task._ds if isinstance(task._ds, dict) else {}]
        parent = task._parent
        while parent is not None:
            ds = getattr(parent, "_ds", None)
            if isinstance(ds, dict):
                sources_ds.append({k: v for k, v in ds.items() if k not in BLOCK_KEYS})
            parent = getattr(parent, "_parent", None)
        lookups = []
        for text in set(strings(sources_ds)):
            if "lookup(" in text or "query(" in text or "q(" in text:
                _, found = template_references(text)
                lookups += found
        loop_files = task.loop_with in FILE_LOOPS if task.loop_with else False
        search = task.get_search_path()
        # Other modules that read a local file, such as assemble's src: or uri's src:: any
        # argument that names a file in the project or its roles.
        named = set()
        # Includes and imports load their files as tasks or variables, which is traced already.
        if module not in LOCAL_SOURCES and not remote and not module.startswith(("include", "import")):
            roots = [os.path.realpath(".") + os.sep] + [r + os.sep for r in self.role_paths]
            # Top-level arguments and those one level down, such as build: {path: site}.
            pairs = list(args.items()) + [(k, v) for value in args.values() if isinstance(value, dict) for k, v in value.items()]
            for key, value in pairs:
                if key in ("dest", "chdir", "creates", "removes", "name", "state") or not isinstance(value, str) \
                        or not value or "{{" in value or "\n" in value or len(value) > 255:
                    continue
                for kind in (("templates", "files") if key == "template" else ("files", "templates")):
                    path = self.find(search, kind, value)
                    if path and any(path.startswith(r) for r in roots) and path.rstrip("/") != os.path.realpath("."):
                        named.add(path)
                        break
        if not sources and not lookups and not loop_files and not named:
            return

        kind = "templates" if module in ("template", "win_template") else "files"
        needs_vars = any("{{" in s for s in sources) or task.loop is not None or lookups
        found = set(named)
        patterns = set()
        unresolved = False

        if not needs_vars:
            for source in sources:
                path = self.find(search, kind, source)
                if path:
                    found.add(path)
                else:
                    unresolved = True
                    patterns |= pattern_for(search, kind, source)
        else:
            hosts = context.hosts[:MAX_HOSTS] or [None]
            if len(context.hosts) > MAX_HOSTS and host_dependent(task, sources):
                # The other hosts may name other files, so fall back to what any name could be.
                unresolved = True
                for source in sources:
                    patterns |= pattern_for(search, kind, source)
            # A name that reads a fact or what an earlier task sets, even behind default(), is
            # only known when the task runs: it may be any file the name could match.
            for source in sources:
                found_names = expression_references(source)
                if any((n.startswith("ansible_") and n not in NOT_FACTS) or n in self.produced for n in found_names):
                    unresolved = True
                    patterns |= pattern_for(search, kind, source)
            for host in hosts:
                try:
                    templar, variables = self.templar(task, context, host)
                    items, loop_var = self.loop_items(task, templar, variables)
                except Exception:
                    unresolved = True
                    for source in sources:
                        patterns |= pattern_for(search, kind, source)
                    break
                for item in items:
                    if item is not _NO_ITEM:
                        templar.available_variables = dict(variables, **{loop_var: item})
                    if loop_files and item is not _NO_ITEM:
                        file_kind = "templates" if task.loop_with == "template" else "files"
                        for term in item if isinstance(item, list) else [item]:
                            if isinstance(term, str):
                                path = self.find(search, file_kind, term)
                                if path:
                                    found.add(path)
                                elif task.loop_with == "fileglob":
                                    patterns |= pattern_for(search, "files", term, glob=True)
                    for source in sources:
                        try:
                            value = templar.template(trusted(source))
                        except Exception:
                            value = None
                        path = self.find(search, kind, value) if isinstance(value, str) else None
                        if path:
                            found.add(path)
                        else:
                            unresolved = True
                            patterns |= pattern_for(search, kind, source)
        unknown = [s for s in sources] if unresolved else []
        for name, call_args in lookups:
            lookup_kind = "templates" if name == "template" else "files"
            for arg in call_args:
                value = getattr(arg, "value", None)
                if isinstance(value, str):
                    path = self.find(search, lookup_kind, value)
                    if path:
                        found.add(path)
                    else:
                        patterns |= pattern_for(search, lookup_kind, value, glob=name == "fileglob")
                elif arg is not None:
                    # Such as 'certs/' + inventory_hostname + '.pem': match what it could name.
                    source = expression_source(arg)
                    unknown.append(source)
                    patterns |= pattern_for(search, lookup_kind, source, glob=name == "fileglob")

        for path in sorted(found):
            record["files"].append(path)
            if kind == "templates" or path.endswith(".j2"):
                self.add_template(path, search)
                reads |= set(self.templates.get(path, {}).get("reads", []))
        # Templates whose names are worked out at run time: any that could match may be read.
        for path in self.matching_files(search, patterns):
            if path.endswith(".j2") or "/templates/" in path:
                self.add_template(path, search)
                reads |= set(self.templates.get(path, {}).get("reads", []))
        record["patterns"] = sorted(patterns)
        record["unresolved"] = sorted(set(unknown))

    def matching_files(self, search, patterns, subs=("templates", "files")):
        if not patterns:
            return []
        regexes = [re.compile(p) for p in patterns]
        found = set()
        for base in search:
            for sub in subs:
                for path in walk_files(os.path.join(base, sub)):
                    if any(r.match(path) for r in regexes):
                        found.add(path)
        return sorted(found)

    def find(self, search, kind, source):
        if not source:
            return None
        try:
            path = self.loader.path_dwim_relative_stack(search, kind, source)
        except Exception:
            return None
        if path and os.path.exists(path):
            path = os.path.realpath(path)
            return path + "/" if os.path.isdir(path) else path
        return None

    def add_template(self, path, search):
        if path in self.templates or path.endswith("/"):
            return
        self.templates[path] = {"reads": [], "files": []}
        try:
            with open(path, encoding="utf-8", errors="replace") as f:
                source = f.read()
        except OSError:
            return
        from jinja2 import nodes
        names, lookups = template_references(source)
        files = []
        try:
            tree = jinja().parse(source)
            for node in tree.find_all((nodes.Include, nodes.Import, nodes.FromImport, nodes.Extends)):
                target = getattr(node, "template", None)
                if isinstance(target, nodes.Const) and isinstance(target.value, str):
                    # Ansible looks beside the template too.
                    beside = os.path.join(os.path.dirname(path), target.value)
                    found = os.path.realpath(beside) if os.path.isfile(beside) else self.find(search, "templates", target.value)
                    if found:
                        files.append(found)
        except Exception:
            pass
        for name, call_args in lookups:
            for arg in call_args:
                if isinstance(getattr(arg, "value", None), str):
                    found = self.find(search, "templates" if name == "template" else "files", arg.value)
                    if found:
                        files.append(found)
        self.templates[path] = {"reads": sorted(names), "files": sorted(set(files))}
        for nested in files:
            self.add_template(nested, search)
            self.templates[path]["reads"] = sorted(set(self.templates[path]["reads"]) | set(self.templates.get(nested, {}).get("reads", [])))

    def templar(self, task, context, host):
        from ansible.template import Templar
        key = (id(task), host)
        cached = self._vars_cache.get(key)
        if cached is None:
            host_object = self.inventory.get_host(host) if host else None
            variables = self.variable_manager.get_vars(play=context.play, host=host_object, task=task)
            variables["ansible_search_path"] = task.get_search_path()
            # Keeping the task keeps its id from going to another task.
            cached = self._vars_cache[key] = (task, variables)
        variables = dict(cached[1])
        return Templar(loader=self.loader, variables=variables), variables

    def loop_items(self, task, templar, variables):
        loop_var = "item"
        control = getattr(task, "loop_control", None)
        if control is not None and getattr(control, "loop_var", None):
            loop_var = control.loop_var
        if task.loop is None:
            return [_NO_ITEM], loop_var
        terms = task.loop
        if isinstance(terms, str):
            terms = templar.template(trusted(terms))
        else:
            terms = templar.template(terms)
        if not task.loop_with:
            return list(terms) if isinstance(terms, list) else [terms], loop_var
        if not isinstance(terms, list):
            terms = [terms]
        if task.loop_with in FILE_LOOPS:
            return [t for t in terms], loop_var
        from ansible.plugins.loader import lookup_loader
        plugin = lookup_loader.get(task.loop_with, loader=self.loader, templar=templar)
        return list(plugin.run(terms, variables=variables, wantlist=True)), loop_var

    # Dynamic includes

    def expand_include(self, task, context, record):
        """Loads what a dynamic include brings in, for every host and loop item, since each may
        include a different file."""
        import ansible.constants as C
        if task.action in C._ACTION_INCLUDE_ROLE:
            raw_name = str(getattr(task, "_role_name", None) or task.args.get("name"))
            names = {raw_name}
            if "{{" in raw_name:
                # A role named from a variable or loop item: each name it can be, for every host.
                names = set()
                try:
                    if len(context.hosts) > MAX_HOSTS:
                        raise RuntimeError("it has more than %d hosts" % MAX_HOSTS)
                    for host in context.hosts[:MAX_HOSTS] or [None]:
                        templar, variables = self.templar(task, context, host)
                        items, loop_var = self.loop_items(task, templar, variables)
                        for item in items:
                            if item is not _NO_ITEM:
                                templar.available_variables = dict(variables, **{loop_var: item})
                            names.add(str(templar.template(trusted(raw_name))))
                except Exception as error:
                    self.unexpanded(record, error)
                    return
            for name in sorted(names):
                # A role that includes the same tasks of itself would never end; other tasks of it are fine.
                key = ("role", name, str(getattr(task, "_from_files", {}).get("tasks") or task.args.get("tasks_from") or "main"))
                if key in self._including:
                    self.unexpanded(record, "it includes itself")
                    continue
                include = task
                if name != raw_name:
                    include = task.copy()
                    include._role_name = name
                try:
                    blocks, _ = include.get_block_list(play=context.play, variable_manager=self.variable_manager, loader=self.loader)
                except Exception as error:
                    self.unexpanded(record, error)
                    continue
                self.walk_included(blocks, context, record, key)
            return

        from ansible.playbook.helpers import load_list_of_blocks
        raw = task.args.get("_raw_params") or task.args.get("file")
        paths = set()
        failure = None
        hosts = context.hosts[:MAX_HOSTS] or [None]
        if len(context.hosts) > MAX_HOSTS and host_dependent(task, [raw]):
            failure = "it has more than %d hosts" % MAX_HOSTS
        for host in hosts:
            try:
                templar, variables = self.templar(task, context, host)
                items, loop_var = self.loop_items(task, templar, variables)
                for item in items:
                    if item is not _NO_ITEM:
                        templar.available_variables = dict(variables, **{loop_var: item})
                    name = templar.template(trusted(raw)) if isinstance(raw, str) else raw
                    path = self.find_tasks_file(task, name)
                    if path:
                        paths.add(path)
                    else:
                        failure = failure or "can't find %s" % name
            except Exception as error:
                failure = failure or first_line(error)
        if failure:
            # Every file the name could be, so changes to the variables they read are traced too.
            possible = self.possible_task_files(task, raw)
            if possible:
                record["unexpanded"] = True
                paths |= possible
            else:
                self.unexpanded(record, failure)
        # build_parent_block() takes apply: out of the arguments, so each file gets it back.
        apply = task.args.get("apply")
        for path in sorted(paths):
            if path in self._including:
                continue
            try:
                data = load_trusted(self.loader, path) or []
                if apply is not None:
                    task.args["apply"] = dict(apply)
                # As Ansible's strategy does: only parent_block, so apply:'s tags and keywords reach the tasks.
                blocks = load_list_of_blocks(
                    data, play=context.play, parent_block=task.build_parent_block(), role=task._role,
                    use_handlers=False, variable_manager=self.variable_manager, loader=self.loader)
            except Exception as error:
                self.unexpanded(record, error)
                continue
            self.walk_included(blocks, context, record, path)

    def possible_task_files(self, task, raw):
        """Task files next to the including file or in its role's tasks that a name with unknown
        parts could be."""
        if not isinstance(raw, str) or "{{" not in raw:
            return set()
        file, _ = position(task)
        folders = {os.path.dirname(file)} if file else set()
        if task._role is not None:
            folders.add(os.path.join(task._role._role_path, "tasks"))
        regexes = [re.compile(p) for p in pattern_for(sorted(folders), "", raw, subs=[""])]
        found = set()
        for folder in folders:
            for path in walk_files(folder):
                if path != file and path.endswith((".yml", ".yaml")) and any(r.match(path) for r in regexes):
                    found.add(path)
        return found

    def walk_included(self, blocks, context, record, key):
        # An include that includes itself would never end.
        self._including.append(key)
        try:
            for block in blocks:
                self.walk(block, context, handler=False, included_by=record["id"])
        finally:
            self._including.pop()

    def find_tasks_file(self, task, name):
        """Where Ansible finds an include_tasks file: next to the including file, in the role's
        tasks, then along the search path."""
        if not isinstance(name, str) or not name:
            return None
        if os.path.isabs(name):
            return os.path.realpath(name) if os.path.isfile(name) else None
        file, _ = position(task)
        candidates = [os.path.join(os.path.dirname(file), name)] if file else []
        if task._role is not None:
            candidates.append(os.path.join(task._role._role_path, "tasks", name))
        try:
            candidates.append(self.loader.path_dwim_relative_stack(task.get_search_path(), "tasks", name))
        except Exception:
            pass
        candidates.append(self.loader.path_dwim(name))
        for candidate in candidates:
            if candidate and os.path.isfile(candidate):
                return os.path.realpath(candidate)
        return None

    def unexpanded(self, record, error):
        """Marks an include whose files couldn't all be worked out. It matters only when a changed
        file may be one of them, which ChangeImpact reports on that file, so it's no warning of
        its own: roles such as Galaxy ones often have includes for other platforms that can't load."""
        record["unexpanded"] = True
        record["unexpandedReason"] = record.get("unexpandedReason") or (error if isinstance(error, str) else first_line(error))

    # Variable definitions

    def add_variable_definitions(self):
        """Who defines each variable, and from what: role defaults and vars, group_vars, host_vars, and the inventory."""
        roots = {os.path.realpath(".")}
        # group_vars and host_vars beside a playbook in a subfolder load too.
        roots |= {os.path.dirname(os.path.realpath(p)) for p in self.request["playbooks"]}
        for path in self.request.get("inventory", []):
            roots.add(os.path.realpath(path if os.path.isdir(path) else os.path.dirname(path) or "."))
        files = set(self.var_files)
        for root in roots:
            for sub in ("group_vars", "host_vars"):
                files |= walk_files(os.path.join(root, sub))
        for role in self.role_paths:
            for sub in ("defaults", "vars"):
                files |= walk_files(os.path.join(role, sub))
        # By their real paths, so a change git reports at a symlink's target is a vars change.
        self.var_files |= files
        for path in sorted(files):
            try:
                data = self.loader.load_from_file(path)
            except Exception:
                continue
            if isinstance(data, dict):
                for name, value in data.items():
                    self.define(name, value)
        for group in self.inventory.groups.values():
            for name, value in group.get_vars().items():
                self.define(name, value)
        for host in self.inventory.hosts.values():
            for name, value in host.get_vars().items():
                self.define(name, value)
        search = [os.path.realpath(".")] + sorted(self.role_paths)
        for name, templates in self.template_lookups.items():
            for template in templates:
                path = self.find(search, "templates", template)
                if path:
                    self.add_template(path, search)
                    self.definitions.setdefault(name, set()).update(self.templates.get(path, {}).get("reads", []))

    # Changed variable files

    def diff_variable_files(self, changed):
        """For each changed file that holds variables, the names whose values changed."""
        results = []
        role_dirs = [os.path.join(r, d) + os.sep for r in self.role_paths for d in ("defaults", "vars")]
        inventories = [os.path.realpath(p) for p in self.request.get("inventories", [])]
        for entry in changed:
            path = os.path.realpath(entry["path"])
            old = entry.get("old")
            parts = path.split(os.sep)
            is_inventory = any(path == inv or (path.startswith(inv + os.sep)) for inv in inventories) \
                and "group_vars" not in parts and "host_vars" not in parts
            is_vars = "group_vars" in parts or "host_vars" in parts or path in self.var_files \
                or any(path.startswith(d) for d in role_dirs)
            is_meta = len(parts) > 2 and parts[-2] == "meta" and parts[-1] in ("main.yml", "main.yaml")
            is_playbook = path in [os.path.realpath(p) for p in self.request["playbooks"]]
            if is_inventory:
                results.append(self.diff_inventory(path, old))
            elif is_vars:
                results.append(self.diff_vars(path, old))
            elif is_meta or is_playbook or path in self.play_files:
                record = self.diff_role_entries(path, old, is_meta)
                if not is_meta:
                    # Names a play's (or import's) vars: added, removed, renamed, or changed.
                    names = play_vars_changes(path, old)
                    if names:
                        record = record or {"file": path, "names": [], "unknown": False, "quiet": []}
                        record["names"] = sorted(set(record["names"]) | names)
                results.append(record)
        return [r for r in results if r]

    def diff_role_entries(self, path, old, is_meta):
        """Role entries whose only changes are their params or vars: which names changed, and
        the entries' lines, so a change there counts only for tasks that read those names."""
        before = role_entries(old, is_meta)
        after = role_entries(path, is_meta)
        keywords = block_keywords() | {"role", "name", "tags", "when"}
        names = set()
        quiet = []
        for key, node in after.items():
            previous = before.get(key)
            if previous is None:
                continue
            new, was = node_value(node), node_value(previous)
            if not isinstance(new, dict) or not isinstance(was, dict):
                continue
            split = lambda entry: (
                {k: v for k, v in entry.items() if k in keywords},
                dict((entry.get("vars") or {}) if isinstance(entry.get("vars"), dict) else {},
                     **{k: v for k, v in entry.items() if k not in keywords and k != "vars"}),
            )
            (new_rest, new_vars), (old_rest, old_vars) = split(new), split(was)
            # Tags (and a name beside role:) only decide which tags reach the role's tasks,
            # not what those tasks do.
            label = lambda rest, entry: {k: v for k, v in rest.items()
                                         if k != "tags" and not (k == "name" and "role" in entry)}
            if label(new_rest, new) != label(old_rest, was):
                continue
            changed = changed_names(old_vars, new_vars)
            names |= changed
            if re.search(r"\bnever\b", str(was.get("tags"))) and not re.search(r"\bnever\b", str(new.get("tags"))):
                # A full run now runs the role, so the entry's lines count for all of its tasks.
                continue
            if changed or new != was:
                quiet.append([node.start_mark.line + 1, end_line(node)])
        if not quiet:
            return None
        return {"file": path, "names": sorted(names), "unknown": False, "quiet": quiet}

    def group_vars_names(self, group):
        """Names a group's group_vars files define, beside the inventories and playbooks."""
        roots = {os.path.realpath(".")} | {os.path.dirname(os.path.realpath(p)) for p in self.request["playbooks"]}
        for path in self.request.get("inventory", []):
            roots.add(os.path.realpath(path if os.path.isdir(path) else os.path.dirname(path) or "."))
        names = set()
        for root in roots:
            base = os.path.join(root, "group_vars", group)
            files = walk_files(base) if os.path.isdir(base) else set()
            files |= {base + ext for ext in ("", ".yml", ".yaml", ".json") if os.path.isfile(base + ext)}
            for file in files:
                try:
                    data = self.loader.load_from_file(file)
                except Exception:
                    names |= set(raw_names(file))
                    continue
                if isinstance(data, dict):
                    names |= {str(n) for n in data}
        return names

    def load_vars(self, path):
        if path is None or not os.path.exists(path):
            return {}
        data = self.loader.load_from_file(path)
        return data if isinstance(data, dict) else {}

    def diff_vars(self, path, old):
        record = {"file": path, "names": [], "unknown": False}
        try:
            before = self.load_vars(old)
            after = self.load_vars(path)
            record["names"] = sorted(changed_names(before, after))
            if record["names"]:
                record["names"] = sorted(set(record["names"]) | self.vars_file_names.get(path, set()))
        except Exception as error:
            # Such as a file vaulted whole without the password. Every name it defines may have changed.
            record["unknown"] = True
            record["reason"] = first_line(error)
            record["names"] = sorted(set(raw_names(old)) | set(raw_names(path)))
        return record

    def diff_inventory(self, path, old):
        record = {"file": path, "names": [], "unknown": False, "inventory": True, "addedHosts": [], "membership": False}
        try:
            before = inventory_snapshot(self.loader, old) if old else {}
            after = inventory_snapshot(self.loader, path)
        except Exception as error:
            record["unknown"] = True
            record["reason"] = first_line(error)
            return record
        if not after and not before:
            return None
        names = set()
        for key in set(before) | set(after):
            names |= changed_names(before.get(key, {}).get("vars", {}), after.get(key, {}).get("vars", {}))
        old_hosts = {k[5:] for k in before if k.startswith("host:")}
        new_hosts = {k[5:] for k in after if k.startswith("host:")}
        record["addedHosts"] = sorted(new_hosts - old_hosts)
        # A host that joins a group has never run that group's plays, and gets its group_vars.
        joined = {}
        for host in sorted(new_hosts & old_hosts):
            grew = set(after["host:" + host]["groups"]) - set(before["host:" + host]["groups"]) - {"all", "ungrouped"}
            if grew:
                joined[host] = sorted(grew)
        record["joinedGroups"] = joined
        # A host that joins or leaves a group gains or loses that group's variables.
        moved = set()
        for host in new_hosts & old_hosts:
            moved |= set(after["host:" + host]["groups"]) ^ set(before["host:" + host]["groups"])
        for group in moved - {"all", "ungrouped"}:
            for snapshot in (before, after):
                names |= {str(n) for n in snapshot.get("group:" + group, {}).get("vars", {})}
            names |= self.group_vars_names(group)
        membership = any(before.get(k, {}).get("groups") != after.get(k, {}).get("groups") for k in set(before) | set(after))
        record["membership"] = membership or old_hosts != new_hosts
        record["names"] = sorted(names)
        return record


_NO_ITEM = object()


class PlayContext:
    def __init__(self, playbook, index, play, tags, hosts):
        self.playbook = playbook
        self.index = index
        self.play = play
        self.tags = tags
        self.hosts = hosts
        self.reads = set()
        # What the conditions of end_play and end_host tasks so far read, and their lines.
        self.gate = set()
        self.gate_spans = []
        self.gate_ids = []

    def roles_entry_location(self):
        file, line = position(self.play)
        return file, line

    def role_entries(self, name):
        file, line = position(self.play)
        if not file or not line:
            return []
        item = Positions.of(file).item(line)
        if not item:
            return []
        entry = item.keys.get("roles")
        return [i for i in sequence_items(file, entry) if role_name(i) == name] if entry else []


def sequence_items(file, entry):
    import yaml
    node = entry[2]
    if not isinstance(node, yaml.SequenceNode):
        return []
    positions = Positions.of(file)
    result = []
    for child in node.value:
        line = child.start_mark.line + 1
        item = positions.item(line)
        if item is None:
            item = Item(child, None) if isinstance(child, yaml.MappingNode) else ScalarItem(child)
        result.append(item)
    return result


class ScalarItem:
    """A role entry written as a plain name."""

    def __init__(self, node):
        self.node = node
        self.start = node.start_mark.line + 1
        self.end = end_line(node)
        self.keys = {}
        self.parent = None

    def key_range(self, name):
        return None


def role_name(item):
    import yaml
    if isinstance(item.node, yaml.ScalarNode):
        return item.node.value
    for key in ("role", "name"):
        entry = item.keys.get(key)
        if entry and isinstance(entry[2], yaml.ScalarNode):
            return entry[2].value
    return None


def meta_entries(path, name):
    if not os.path.exists(path):
        return []
    positions = Positions.of(os.path.realpath(path))
    import yaml
    root = positions.root
    if not isinstance(root, yaml.MappingNode):
        return []
    for key, value in root.value:
        if isinstance(key, yaml.ScalarNode) and key.value == "dependencies":
            entry = (key.start_mark.line + 1, end_line(value), value)
            return [i for i in sequence_items(os.path.realpath(path), entry) if short_role(role_name(i)) == short_role(name)]
    return []


def short_role(name):
    return (name or "").split("/")[-1]


def walk_files(directory):
    found = set()
    if os.path.isfile(directory):
        found.add(os.path.realpath(directory))
    # Symlinked folders too, such as group_vars/all pointing at shared vars, once each.
    seen = set()
    for root, folders, names in os.walk(directory, followlinks=True):
        real = os.path.realpath(root)
        if real in seen:
            folders[:] = []
            continue
        seen.add(real)
        for name in names:
            if not name.startswith("."):
                found.add(os.path.realpath(os.path.join(root, name)))
    return found


def comparable(value):
    """A value to compare, with vaulted values decrypted. Never leaves this process."""
    if isinstance(value, dict):
        return {str(k): comparable(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [comparable(v) for v in value]
    if isinstance(value, (bool, int, float)) or value is None:
        return value
    try:
        return str(value)
    except Exception:
        # Can't decrypt: compare the ciphertext, which changes whenever the value is re-encrypted.
        ciphertext = getattr(value, "_ciphertext", None)
        return ("vault", ciphertext if ciphertext is not None else id(value))


def raw_names(path):
    """Top-level keys of a YAML file, read as text, for files Ansible can't load."""
    if not path or not os.path.exists(path):
        return []
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            text = f.read()
    except OSError:
        return []
    if text.startswith("$ANSIBLE_VAULT"):
        return []
    return re.findall(r"(?m)^([A-Za-z_][A-Za-z0-9_]*)\s*:", text)


def changed_names(before, after):
    names = set()
    for name in set(before) | set(after):
        if name not in before or name not in after or comparable(before[name]) != comparable(after[name]):
            names.add(str(name))
    return names


def inventory_snapshot(loader, path):
    """Hosts and groups in one inventory source, with their own variables and groups."""
    from ansible.inventory.manager import InventoryManager
    manager = InventoryManager(loader=loader, sources=[path])
    snapshot = {}
    for host in manager.hosts.values():
        snapshot["host:" + host.name] = {
            "vars": {k: v for k, v in host.vars.items() if k not in ("inventory_file", "inventory_dir")},
            "groups": sorted(g.name for g in host.get_groups()),
        }
    for group in manager.groups.values():
        snapshot["group:" + group.name] = {"vars": dict(group.vars), "groups": sorted(c.name for c in group.child_groups)}
    return snapshot


def host_dependent(task, sources):
    """Whether a task's file names or loop items could differ between hosts."""
    loop = task.loop if task.loop is not None else ""
    return any(isinstance(s, str) and "{{" in s for s in sources) or "{{" in str(loop) \
        or (task.loop_with is not None and not isinstance(task.loop, list))


def pattern_for(search, kind, source, glob=False, subs=None):
    """Regexes for the files a source with unknown parts could name. A part only matches across
    folders when the source has a slash in it outside its template expressions."""
    if not isinstance(source, str) or not source:
        return set()
    parts = re.split(r"(\{\{.*?\}\}|\{%.*?%\})", source)
    literal = "".join(p for i, p in enumerate(parts) if i % 2 == 0)
    if not any(i % 2 for i in range(len(parts))) and not glob:
        expression = re.escape(source)
    else:
        pieces = []
        for i, part in enumerate(parts):
            if i % 2:
                pieces.append("[^/]*")
            elif glob:
                pieces.append(fnmatch.translate(part)[4:-3].replace(".*", "[^/]*") if part else "")
            else:
                pieces.append(re.escape(part))
        expression = "".join(pieces)
    if expression.strip("[^/]*") == "":
        # A name with no literal part: only files in the folder its kind reads from, not the
        # task files beside it.
        expression = "[^/]+"
        if kind and subs is None:
            subs = [kind]
    prefixes = []
    if source.startswith("/"):
        return {"^" + expression + "$"}
    for base in search:
        for sub in (subs if subs is not None else [kind, ""] if kind else [""]):
            prefixes.append(re.escape(os.path.realpath(os.path.join(base, sub)).rstrip("/") + "/"))
    _ = literal
    return {"^" + prefix + expression + "$" for prefix in prefixes}


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        with open(OUTPUT, "w") as f:
            json.dump({"error": first_line(error), "detail": traceback.format_exc(), "warnings": warnings}, f)
        sys.exit(1)
