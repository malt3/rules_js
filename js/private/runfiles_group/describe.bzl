"""Forward intact runfiles edges and partition only the selected remainder."""

load("@bazel_skylib//lib:paths.bzl", "paths")
load("@rules_runfiles_group//runfiles_group:describe.bzl", "describe")
load("//js/private:js_helpers.bzl", "gather_npm_sources")
load("//npm/private:utils.bzl", "utils")

_STORE = utils.package_store_root + "/"
_STORE_PATH = "/node_modules/" + _STORE

def _workspace_owners(files):
    # npm_link_package pairs a public target (whose name the caller chooses)
    # with a store target named <store_root>/<public target>. Require both
    # owners in the runfiles. Imported stores can use additional /pkg targets
    # and own links in other packages when breaking dependency cycles.
    selected = {f.owner: True for f in files if f.owner}
    owners = {}
    for owner in selected:
        if owner.name.startswith(_STORE):
            link = owner.same_package_label(owner.name.removeprefix(_STORE))
            if link in selected:
                owners[owner] = True
                owners[link] = True
    return owners

def _npm_role(f, npm, workspace_owners):
    if f.is_source or not f.owner:
        return "npm_payload" if f in npm else None
    if f.owner in workspace_owners:
        return "workspace_npm" if f.is_directory else "npm_links"

    # Libraries and filegroups can forward package runfiles without forwarding
    # JsInfo.npm_sources. Store outputs are payload trees or routing links.
    if f.owner.name.startswith(_STORE) and _STORE_PATH in "/" + f.short_path:
        return "npm_payload" if f.is_directory else "npm_links"
    if f.is_directory:
        return "npm_payload" if f in npm else None

    # Bazel 7 lacks File.is_symlink. Restrict its fallback to generated public
    # package entries and bin shims with the matching link target.
    _, sep, tail = ("/" + f.short_path).rpartition("/node_modules/")
    if sep:
        if tail.startswith(".bin/") and (f in npm or f.owner.name.startswith("node_modules/")):
            return "npm_links"
        if getattr(f, "is_symlink", True) and (f in npm or f.owner.name == "node_modules/" + tail):
            return "npm_links"
    return "npm_payload" if f in npm else None

def _edges(ctx):
    # These are exactly the default_runfiles merged by gather_runfiles or by
    # the two npm rules. Only data also adds DefaultInfo.files.
    deps = {}
    for attr in ctx.rule.attr._runfiles_group_attrs:
        value = getattr(ctx.rule.attr, attr)
        for dep in (value if type(value) == "list" else [value]):
            if dep:
                deps[dep.label] = dep
    return deps

def _file_path(prefix, f):
    # Artifact short paths are already normalized except for the external
    # repository prefix. Avoid normalizing every component of every npm path.
    path = f.short_path
    return path[3:] if path.startswith("../") else prefix + path

def _destinations(rf, prefix, file_paths):
    # SymlinkEntry identity is not meaningful. A root mapping can also spell
    # the same destination as a workspace mapping or an ordinary file.
    result = [file_paths[f] for f in rf.files.to_list()]
    result.extend([paths.normalize(prefix + l.path) for l in rf.symlinks.to_list()])
    result.extend([paths.normalize(l.path) for l in rf.root_symlinks.to_list()])
    return result

def _supplies_inits(ctx, rf, destinations, prefix):
    # Runfiles has no public supplier flag. An edge with explicit initializers
    # can still generate names when a parent adds a Python module. Ask about
    # a fresh path before projecting such an edge. This probe is never shipped.
    if rf.files:
        example = rf.files.to_list()[0]
    elif rf.symlinks:
        example = rf.symlinks.to_list()[0].target_file
    else:
        example = rf.root_symlinks.to_list()[0].target_file
    occupied = {p.removeprefix(prefix).partition("/")[0]: True for p in destinations}
    for i in range(len(occupied) + 1):
        name = "_js_probe_" + str(i)
        if name not in occupied:
            break
    return bool(rf.merge(ctx.runfiles(symlinks = {name + "/module.py": example})).empty_filenames)

def _edges_to_merge(ctx, prefix, file_paths, blocked, has_empties):
    # The aspect can forward the complete child or replace it with a single entry.
    # Prefer intact suppliers, then canonical label order. For partial edges keep
    # the child's unclaimed inputs under its label, splitting out npm below.
    # For identical closures the first label wins, even if it is opaque.
    # The aspect reveals which children are described only during the merge.
    deps = _edges(ctx)
    forward = {}
    covered = {}
    visited = {}
    projected = {}
    empties = {}
    projected_supplier = False

    def _order(label):
        child = deps[label][DefaultInfo].default_runfiles
        return (0 if child and child.empty_filenames else 1, label)

    # Reserve an intact supplier with its mappings before an overlapping
    # alias. This keeps its original pieces available through a diamond.
    for label in sorted(deps, key = _order if has_empties else None):
        dep = deps[label]
        rf = dep[DefaultInfo].default_runfiles
        if not rf or rf in visited:
            continue
        visited[rf] = True
        destinations = _destinations(rf, prefix, file_paths)
        empty_paths = rf.empty_filenames.to_list()

        # Initializers are provisional until Bazel masks directory children.
        # They must never claim a real destination such as a late root link.
        if not destinations and not empty_paths:
            continue

        if any([p in covered or p in blocked for p in destinations]) or any([p in empties for p in empty_paths]):
            if not projected_supplier:
                projected_supplier = bool(empty_paths) or _supplies_inits(ctx, rf, destinations, prefix)
            for path in destinations:
                projected.setdefault(path, label)
            continue
        forward[label] = True
        for path in empty_paths:
            empties[path] = True
        for path in destinations:
            covered[path] = True

    def _forward(_ctx, dep):
        return "forward" if dep.label in forward else None

    # Let the aspect decide whether an edge has its own description. Opaque
    # edges can carry npm files too, but the API permits just one fallback entry.
    def _opaque(_ctx, dep):
        if dep.label in forward:
            return describe.entry(name = dep.label, content = dep[DefaultInfo].default_runfiles)
        return None

    merges = [describe.merge_from(attr, on_described = _forward, fallback = _opaque) for attr in ctx.rule.attr._runfiles_group_attrs]
    return merges, projected, covered, empties, visited, projected_supplier

def _without_inherited(entries, inherited):
    omit = {entry: True for entry in inherited.to_list()}
    return depset([entry for entry in entries.to_list() if entry not in omit])

def _synthetic_node(target, ctx, rf, children, executable, actual_empties):
    # A supplier can add or suppress implicit initializers only after merging.
    # Keep one group for consumers that check empty filenames per group, but
    # preserve the input pieces. A packager masking a redundant directory
    # mapping needs the original supplier to recompute the visible names.
    inherited = ctx.runfiles().merge_all(children)
    own = ctx.runfiles(
        transitive_files = _without_inherited(rf.files, inherited.files),
        symlinks = _without_inherited(rf.symlinks, inherited.symlinks),
        root_symlinks = _without_inherited(rf.root_symlinks, inherited.root_symlinks),
    )

    # An implicit tool edge outside _runfiles_group_attrs can also contribute
    # a supplier. Never substitute a reconstruction that loses its names.
    if {p: True for p in own.merge(inherited).empty_filenames.to_list()} != actual_empties:
        return describe.node(
            add = [describe.entry(name = target.label, content = rf, do_not_merge = True)],
            merge_from = [],
            executable_group = target.label if executable else None,
        )

    # A Python supplier can be dormant when the child already has explicit
    # initializers. Forward its pieces even if it contributes no empty names
    # until a Python module is added by the parent.
    def _opaque(_ctx, dep):
        child = dep[DefaultInfo].default_runfiles
        return describe.entry(name = dep.label, content = child) if child else None

    return describe.node(
        add = [describe.entry(name = target.label, content = own, do_not_merge = True)],
        merge_from = [
            describe.merge_from(attr, into = target.label, do_not_merge = True, fallback = _opaque)
            for attr in ctx.rule.attr._runfiles_group_attrs
        ],
        executable_group = target.label if executable else None,
    )

def _partition(target, ctx, executable = None):
    rf = target[DefaultInfo].default_runfiles
    if not rf:
        return describe.node(merge_from = [])

    prefix = ctx.workspace_name + "/"
    add = []

    # A path alone cannot represent multiple distinct Files, or a workspace
    # and root link to the same place. Keep *all* components of such a path
    # together for strict validation and Bazel's effective-path resolution.
    # Every selected edge merges its entire default_runfiles. Index the paths
    # once here and reuse them when checking those children for overlap.
    file_paths = {f: _file_path(prefix, f) for f in rf.files.to_list()}
    seen = {}
    blocked = {}
    for path in _destinations(rf, prefix, file_paths):
        if path in seen:
            blocked[path] = True
        seen[path] = True

    # Bazel can share one output between equivalent actions from distinct
    # libraries. A transitive JsInfo edge need not have an owning data label.
    # Pick a stable owner for its group without dropping either File.
    shared_owners = {}
    if blocked:
        for f, path in file_paths.items():
            if path in blocked and f.owner:
                shared_owners[path] = min(f.owner, shared_owners.get(path, f.owner))

    names = {}
    if executable:
        names[_file_path(prefix, executable)] = target.label
        for f in target[OutputGroupInfo].launcher_js.to_list():
            names[_file_path(prefix, f)] = target.label
        for f in target[OutputGroupInfo].node_runtime.to_list():
            names[_file_path(prefix, f)] = "rules_js#node"
        blocked.update(names)

    actual_empties = {path: True for path in rf.empty_filenames.to_list()}
    merges, projected, covered, empties, children, projected_supplier = _edges_to_merge(ctx, prefix, file_paths, blocked, actual_empties)
    if projected_supplier or empties != actual_empties:
        return _synthetic_node(target, ctx, rf, children.keys(), executable, actual_empties)

    # Data also supplies default outputs. Select from the parent's actual
    # files so that omitted types, unselected JsInfo channels and data_runfiles
    # cannot leak in. A copied source has the same logical path.
    data = getattr(ctx.rule.attr, "data", [])
    for dep in sorted(data, key = _label):
        # Extra outputs are outside the child's default runfiles. Reusing
        # its label would merge them into a forwarded group with that name,
        # changing its membership and potentially its kind and rank.
        # The group may also arrive through another dependency in a diamond.
        child = dep[DefaultInfo].default_runfiles
        has_runfiles = child and (child.files or child.symlinks or child.root_symlinks or child.empty_filenames)
        name = "rules_js#data_outputs/{}".format(dep.label) if has_runfiles else dep.label
        for f in dep[DefaultInfo].files.to_list():
            projected.setdefault(_file_path(prefix, f), name)

    npm = {f: True for f in gather_npm_sources([target], data).to_list()}
    workspace_owners = _workspace_owners(file_paths)
    files = {}
    third_party = {}
    shared_groups = {}
    for f, path in file_paths.items():
        if path in covered:
            continue
        name = names.get(path)
        if name == None:
            owner = shared_owners.get(path, f.owner or target.label)
            role = _npm_role(f, npm, workspace_owners)
            if role:
                # The store label includes the package version and peer variant.
                # Keep routes separate even when they have the same owner.
                name = "rules_js#{}/{}".format(role, owner)
                if role != "workspace_npm":
                    third_party[name] = True
            else:
                name = projected.get(path)
                if name == None:
                    # A transitive JsInfo source can have the same owner as a
                    # forwarded group, even through a source-less js_library.
                    # Keep these extra outputs out of that group's metadata.
                    if owner == target.label and executable:
                        name = "rules_js#first_party"
                    elif f.is_source or owner == target.label:
                        name = owner
                    else:
                        name = "rules_js#sources/{}".format(owner)
            if path in blocked:
                names[path] = name
        if path in shared_owners:
            shared_groups[name] = True
        files.setdefault(name, []).append(f)

    symlinks = {}
    roots = {}
    for links, groups, base in [(rf.symlinks, symlinks, prefix), (rf.root_symlinks, roots, "")]:
        for link in links.to_list():
            path = paths.normalize(base + link.path)
            if path in covered:
                continue
            name = names.get(path, projected.get(path, "rules_js#first_party"))
            groups.setdefault(name, {})[(link.path, link.target_file)] = link
            files.setdefault(name, [])

    for name, members in files.items():
        # The shared file may arrive before or after a private source when
        # library deps are reordered. Keep the same order in the archive.
        if name in shared_groups:
            members = sorted(members, key = _short_path)
        content = depset(members)
        if name in symlinks or name in roots:
            content = ctx.runfiles(
                transitive_files = content,
                symlinks = depset(symlinks.get(name, {}).values()),
                root_symlinks = depset(roots.get(name, {}).values()),
            )
        if name == "rules_js#node":
            add.append(describe.entry(name = name, content = content, kind = "foundation", rank = describe.RANK_FOUNDATION))
        else:
            add.append(describe.entry(
                name = name,
                content = content,
                kind = "third_party" if name in third_party else "first_party",
                rank = describe.RANK_SHARED_DEPS if name in third_party else describe.RANK_EXECUTABLE,
                do_not_merge = executable != None and name == target.label,
            ))
    return describe.node(add = add, merge_from = merges, executable_group = target.label if executable else None)

def _short_path(f):
    return f.short_path

def _label(dep):
    return dep.label

def _library(target, ctx):
    return _partition(target, ctx)

def _binary(target, ctx):
    return _partition(target, ctx, target[DefaultInfo].files_to_run.executable)

binary_describer = describe.make_describer_rule(describe = _binary)
library_describer = describe.make_describer_rule(describe = _library)
