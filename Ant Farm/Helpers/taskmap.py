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
    argv += request["playbooks"]
    cli = PlaybookCLI(argv)
    cli.parse()
    loader, inventory, variable_manager = cli._play_prereqs()
    guard_lookups()

    mapper = Mapper(loader, inventory, variable_manager, request)
    for path in request["playbooks"]:
        try:
            mapper.add_playbook(path)
        except Exception as error:
            warn("Couldn't load %s: %s" % (path, first_line(error)))
    mapper.add_variable_definitions()
    result = {
        "playbooks": mapper.playbooks,
        "tasks": mapper.tasks,
        "handlers": mapper.handlers,
        "templates": mapper.templates,
        "variables": {name: sorted(refs) for name, refs in mapper.definitions.items()},
        "roles": sorted(mapper.role_paths),
        "changedVariables": mapper.diff_variable_files(request.get("changedFiles", [])),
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
    return names, lookups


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
        self._walk(self.root, None)

    def _walk(self, node, parent):
        import yaml
        if isinstance(node, yaml.SequenceNode):
            for child in node.value:
                if isinstance(child, yaml.MappingNode):
                    item = Item(child, parent)
                    self.items.setdefault(item.start, item)
                    self._walk(child, item)
                else:
                    self._walk(child, parent)
        elif isinstance(node, yaml.MappingNode):
            for _, value in node.value:
                self._walk(value, parent)

    def item(self, line):
        return self.items.get(line)


class Item:
    def __init__(self, node, parent):
        import yaml
        self.node = node
        self.parent = parent
        self.start = node.start_mark.line + 1
        self.end = end_line(node)
        self.keys = {}
        for key, value in node.value:
            if isinstance(key, yaml.ScalarNode):
                self.keys[key.value] = (key.start_mark.line + 1, end_line(value), value)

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
        """Lines of this mapping outside its child lists, such as a block's when: or become:."""
        return subtract([self.start, self.end], self.child_items(child_keys))


def end_line(node):
    """The last line a node's own text is on. A block collection's end mark is where the next token
    starts, so its end is the end of its last child."""
    import yaml
    if isinstance(node, yaml.MappingNode) and node.value and node.flow_style is not True:
        return end_line(node.value[-1][1])
    if isinstance(node, yaml.SequenceNode) and node.value and node.flow_style is not True:
        return end_line(node.value[-1])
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
    ranges = ranges if ranges is not None else [[item.start, item.end]]
    quiet = [r for r in (item.key_range(k) for k in inert) if r]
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
        self.role_paths = set()
        self.var_files = set()
        self._vars_cache = {}

    def define(self, name, value):
        refs = self.definitions.setdefault(str(name), set())
        refs |= expression_references(value)

    # Plays

    def add_playbook(self, path):
        from ansible.playbook import Playbook
        playbook = Playbook.load(path, variable_manager=self.variable_manager, loader=self.loader)
        entry = {"path": path, "plays": []}
        self.playbooks.append(entry)
        for play in playbook.get_plays():
            index = len(entry["plays"])
            self.add_play(path, index, play, entry)

    def add_play(self, playbook, index, play, entry):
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
        file, line = position(play)
        header = None
        variables = {}
        if file and line:
            item = Positions.of(file).item(line)
            if item:
                header = span(file, item, item.header(("tasks", "pre_tasks", "post_tasks", "handlers", "roles")), INERT_KEYS + ("vars",))
                vars_entry = item.keys.get("vars")
                if vars_entry is not None and hasattr(vars_entry[2], "value") and isinstance(vars_entry[2].value, list):
                    for key, value in vars_entry[2].value:
                        variables[str(key.value)] = [key.start_mark.line + 1, end_line(value)]
        for name, value in (play.vars or {}).items():
            self.define(name, value)
        for vars_file in play.vars_files or []:
            for candidate in vars_file if isinstance(vars_file, list) else [vars_file]:
                try:
                    found = self.loader.path_dwim(templar.template(trusted(candidate)))
                    self.var_files.add(os.path.realpath(found))
                except Exception:
                    pass
        play_tags = sorted(str(t) for t in (play.tags or []))
        entry["plays"].append({
            "index": index,
            "name": play.get_name(),
            "hosts": hosts,
            "tags": play_tags,
            "header": header,
            "variables": variables,
        })
        context = PlayContext(playbook, index, play, play_tags, hosts)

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

    def add_task(self, task, context, handler, included_by):
        import ansible.constants as C
        if task.action in C._ACTION_META:
            return
        file, line = position(task)
        if not file:
            return
        if task._role is not None:
            self.role_paths.add(os.path.realpath(task._role._role_path))

        record = {
            "id": len(self.tasks) + len(self.handlers),
            "playbook": context.playbook,
            "play": context.index,
            "name": task.get_name(),
            "action": str(task.action),
            "role": task._role.get_name() if task._role is not None else None,
            "roleDir": os.path.realpath(task._role._role_path) if task._role is not None else None,
            "file": file,
            "line": line,
            "spans": self.spans(task, file, line, context, handler),
            "tags": sorted(set(str(t) for t in (task.tags or [])) | set(context.tags)),
            "reads": [],
            "conditionReads": [],
            "registers": [],
            "sets": [],
            "files": [],
            "patterns": [],
            "unresolved": [],
            "includedBy": included_by,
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
        reads |= self.parent_reads(task)
        if task.register:
            # A name, or in ansible-core 2.22 and later, a mapping of names to what they hold.
            names = task.register.keys() if isinstance(task.register, dict) else [task.register]
            record["registers"] += [str(name) for name in names]
        if task.action in ("set_fact", "ansible.builtin.set_fact", "include_vars", "ansible.builtin.include_vars"):
            for name, value in (task.args or {}).items():
                if task.action.endswith("set_fact") and name not in ("cacheable",):
                    record["sets"].append(str(name))
                    self.define(name, value)
        for name, value in (task.vars or {}).items():
            self.define(name, value)

        self.resolve_files(task, context, record, reads)
        record["reads"] = sorted(reads)
        record["conditionReads"] = sorted(conditions)
        record["factGated"] = any(n.startswith("ansible_") and n not in NOT_FACTS for n in conditions)

        if handler:
            record["listen"] = [str(n) for n in (task.listen or [])]
            record["handlerName"] = str(task.name or "")
            self.handlers.append(record)
            return
        self.tasks.append(record)

        if task.action in tuple(C._ACTION_INCLUDE_TASKS) + tuple(C._ACTION_INCLUDE_ROLE) + tuple(getattr(C, "_ACTION_INCLUDE", ())):
            self.expand_include(task, context, record)

    def parent_reads(self, task):
        """Variables read where the task is included or imported: blocks, imports, and role entries."""
        names = set()
        parent = task._parent
        while parent is not None:
            ds = getattr(parent, "_ds", None)
            if isinstance(ds, dict):
                names |= expression_references({k: v for k, v in ds.items() if k not in BLOCK_KEYS})
            parent = getattr(parent, "_parent", None)
        role = task._role
        if role is not None:
            for chain_role in (task._parent.get_dep_chain() or []) if task._parent is not None else []:
                names |= expression_references(getattr(chain_role, "_role_params", {}) or {})
                for name, value in (getattr(chain_role, "_role_params", {}) or {}).items():
                    self.define(name, value)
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
                    entries = meta_entries(meta, name)
                    pfile = os.path.realpath(meta)
                for entry in entries:
                    result.append(span(pfile, entry, inert=("tags",)))
        return result

    # Files and loops

    def resolve_files(self, task, context, record, reads):
        args = task.args or {}
        module = task.action.split(".")[-1]
        sources = []
        if module in LOCAL_SOURCES and not args.get("remote_src"):
            for key in LOCAL_SOURCES[module]:
                value = args.get(key)
                if isinstance(value, str) and value:
                    sources.append(value.split()[0] if key in ("_raw_params", "cmd") else value)
                    break
        lookups = []
        for text in strings(args):
            if "lookup(" in text or "query(" in text or "q(" in text:
                _, found = template_references(text)
                lookups += found
        loop_files = task.loop_with in FILE_LOOPS if task.loop_with else False
        if not sources and not lookups and not loop_files:
            return

        kind = "templates" if module in ("template", "win_template") else "files"
        needs_vars = any("{{" in s for s in sources) or task.loop is not None or lookups
        search = task.get_search_path()
        found = set()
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
            if len(context.hosts) > MAX_HOSTS:
                warn("Only the first %d hosts of play “%s” were used to work out file names." % (MAX_HOSTS, context.play.get_name()))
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
        for name, call_args in lookups:
            for arg in call_args:
                value = getattr(arg, "value", None)
                if isinstance(value, str):
                    lookup_kind = "templates" if name == "template" else "files"
                    path = self.find(search, lookup_kind, value)
                    if path:
                        found.add(path)
                    else:
                        patterns |= pattern_for(search, lookup_kind, value, glob=name == "fileglob")
                elif arg is not None:
                    unresolved = True

        for path in sorted(found):
            record["files"].append(path)
            if kind == "templates" or path.endswith(".j2"):
                self.add_template(path, search)
                reads |= set(self.templates.get(path, {}).get("reads", []))
        record["patterns"] = sorted(patterns)
        if unresolved:
            record["unresolved"] = sorted(set(sources))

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
                    found = self.find(search, "templates", target.value)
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
        variables = self._vars_cache.get(key)
        if variables is None:
            host_object = self.inventory.get_host(host) if host else None
            variables = self.variable_manager.get_vars(play=context.play, host=host_object, task=task)
            variables["ansible_search_path"] = task.get_search_path()
            self._vars_cache[key] = variables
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
        import ansible.constants as C
        try:
            templar, variables = self.templar(task, context, context.hosts[0] if context.hosts else None)
            if task.action in C._ACTION_INCLUDE_ROLE:
                blocks, _ = task.get_block_list(play=context.play, variable_manager=self.variable_manager, loader=self.loader)
            else:
                from ansible.playbook.helpers import load_list_of_blocks
                name = task.args.get("_raw_params") or task.args.get("file")
                name = templar.template(trusted(name)) if isinstance(name, str) else name
                if task._role is not None:
                    path = self.loader.path_dwim_relative(task._role._role_path, "tasks", name)
                else:
                    path = self.loader.path_dwim_relative(self.loader.get_basedir(), "", name)
                if not os.path.exists(path):
                    path = self.loader.path_dwim(name)
                data = load_trusted(self.loader, path) or []
                blocks = load_list_of_blocks(
                    data, play=context.play, parent_block=task.build_parent_block(), role=task._role,
                    task_include=task, use_handlers=False, variable_manager=self.variable_manager, loader=self.loader)
        except Exception as error:
            record["unexpanded"] = True
            warn("Couldn't expand “%s” (%s), so changes to what it includes may need the whole role: %s"
                 % (record["name"], record["file"], first_line(error)))
            return
        for block in blocks:
            self.walk(block, context, handler=False, included_by=record["id"])

    # Variable definitions

    def add_variable_definitions(self):
        """Who defines each variable, and from what: role defaults and vars, group_vars, host_vars, and the inventory."""
        roots = {os.path.realpath(".")}
        for path in self.request.get("inventory", []):
            roots.add(os.path.realpath(path if os.path.isdir(path) else os.path.dirname(path) or "."))
        files = set(self.var_files)
        for root in roots:
            for sub in ("group_vars", "host_vars"):
                files |= walk_files(os.path.join(root, sub))
        for role in self.role_paths:
            for sub in ("defaults", "vars"):
                files |= walk_files(os.path.join(role, sub))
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
            if is_inventory:
                results.append(self.diff_inventory(path, old))
            elif is_vars:
                results.append(self.diff_vars(path, old))
        return [r for r in results if r]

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
        except Exception as error:
            record["unknown"] = True
            record["reason"] = first_line(error)
            return record
        record["names"] = sorted(changed_names(before, after))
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
    for root, _, names in os.walk(directory):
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
        return repr(value)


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


def pattern_for(search, kind, source, glob=False):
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
        expression = "[^/]+"
    prefixes = []
    if source.startswith("/"):
        return {"^" + expression + "$"}
    for base in search:
        for sub in ([kind, ""] if kind else [""]):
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
