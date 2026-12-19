"""Descriptions of the default runfiles contributed by JS and npm targets."""

load("@rules_runfiles_group//runfiles_group:describe.bzl", "describe")
load("//js:providers.bzl", "JsInfo")
load("//npm:providers.bzl", "NpmPackageStoreInfo")

def _entry(role, content, kind):
    return describe.entry(
        name = "rules_js#" + role,
        content = content,
        kind = kind,
        rank = describe.RANK_SHARED_DEPS,
    )

def _opaque_runfiles(ctx, dep):
    # gather_runfiles merges this object intact, including its runfiles mappings.
    # Default outputs are a separate channel, admitted only by data-like edges.
    rf = dep[DefaultInfo].default_runfiles
    if not rf or not (rf.files or rf.symlinks or rf.root_symlinks or rf.empty_filenames):
        return None
    if rf.files:
        # filegroup (including npm's /dir alias) can re-export the same npm
        # closure as a JS sibling. Let the sibling retain its finer partition.
        siblings = []
        for attr in getattr(ctx.rule.attr, "_runfiles_group_attrs", []):
            value = getattr(ctx.rule.attr, attr)
            for other in (value if type(value) == "list" else [value]):
                if other and other.label != dep.label and JsInfo in other and getattr(other[JsInfo], "_runfiles_group_owner", None) == other.label:
                    siblings.append(other)
        if siblings:
            covered = _inherited_files(siblings)
            files = rf.files.to_list()
            remaining = [f for f in files if f not in covered]
            if len(remaining) != len(files) and not rf.empty_filenames:
                if not (remaining or rf.symlinks or rf.root_symlinks):
                    return None
                rf = ctx.runfiles(files = remaining, symlinks = rf.symlinks, root_symlinks = rf.root_symlinks)

    # Opaque siblings may re-export each other's files and mappings. Give
    # them one group so merge order cannot assign the same input twice.
    return describe.entry(name = "rules_js#opaque", content = rf)

def _merge(attr):
    return describe.merge_from(attr, fallback = _opaque_runfiles)

def _inherited_files(deps):
    return {f: True for f in depset(transitive = [
        dep[DefaultInfo].default_runfiles.files
        for dep in deps
        if dep[DefaultInfo].default_runfiles
    ]).to_list()}

def _library(target, ctx):
    # srcs/types/deps bring in default_runfiles, even when a binary doesn't
    # select their JsInfo sources. Forward their groups without reclassifying
    # their files. A library with no data outputs adds nothing of its own.
    attrs = ctx.rule.attr
    add = []
    if ctx.rule.files.data:
        inherited = _inherited_files(attrs.data + attrs.srcs + attrs.types + attrs.deps)
        added = [f for f in target[DefaultInfo].default_runfiles.files.to_list() if f not in inherited]
        if added:
            add.append(_entry("first_party", depset(added), "first_party"))
    return describe.node(add = add, merge_from = [_merge(a) for a in ["data", "srcs", "types", "deps"]])

def _store(_target, ctx):
    # The virtual store is exposed through NpmPackageStoreInfo. Its default
    # runfiles are exactly those of src (or empty for a terminal store).
    return describe.node(merge_from = [_merge("src")] if ctx.rule.attr.src else [])

def _link(target, ctx):
    src = ctx.rule.attr.src
    inherited = _inherited_files([src])
    store_files = {f: True for f in src[NpmPackageStoreInfo].transitive_files.to_list()}
    npm = {f: True for f in target[JsInfo].npm_sources.to_list()}
    payload = []
    links = []
    sources = []
    for f in target[DefaultInfo].default_runfiles.files.to_list():
        if f in inherited:
            continue
        if f not in npm:
            sources.append(f)
        elif f.owner == target.label or (f in store_files and not f.is_directory) or getattr(f, "is_symlink", False):
            # The link rule owns the public link and .bin shims. Store rules
            # produce directories for payloads and symlink artifacts for routing.
            links.append(f)
        else:
            payload.append(f)
    return describe.node(
        add = [
            _entry(role, depset(files), kind)
            for role, files, kind in [
                ("first_party", sources, "first_party"),
                ("npm_links", links, "third_party"),
                ("npm_payload", payload, "third_party"),
            ]
            if files
        ],
        merge_from = [_merge("src")],
    )

def _is_npm_route(f):
    if f.is_directory or f.is_source:
        return False
    if getattr(f, "is_symlink", False):
        return True

    # On Bazel 7 File does not expose is_symlink. Recognize package entry
    # points and .bin shims only within an explicitly declared npm channel.
    path, sep, tail = ("/" + f.short_path).rpartition("/node_modules/")
    if not sep:
        return False
    parts = tail.split("/")
    return len(parts) == 1 or (len(parts) == 2 and (parts[0].startswith("@") or parts[0] == ".bin"))

def _binary(target, ctx):
    deps = ctx.rule.attr.data
    merges = [_merge("data")]
    if ctx.configuration.coverage_enabled and hasattr(ctx.rule.attr, "_lcov_merger"):
        deps = deps + [ctx.rule.attr._lcov_merger]
        merges.append(_merge("_lcov_merger"))
    claimed = _inherited_files(deps)
    executable = target[DefaultInfo].files_to_run.executable
    runtime = target[OutputGroupInfo].node_runtime
    for f in runtime.to_list():
        claimed[f] = True
    claimed[executable] = True

    # Project the consumer's actual selection, including copied data, direct
    # outputs and transitive JsInfo-only sources. In particular both artifacts
    # for a source and its copy belong to the same logical runfiles path.
    npm = {f: True for f in depset(transitive = [
        dep[JsInfo].npm_sources
        for dep in ctx.rule.attr.data
        if JsInfo in dep
    ]).to_list()}
    links = []
    payload = []
    sources = []
    for f in target[DefaultInfo].default_runfiles.files.to_list():
        if f in claimed:
            continue
        if f not in npm:
            sources.append(f)
        elif _is_npm_route(f):
            links.append(f)
        else:
            payload.append(f)
    add = [
        describe.entry(name = target.label, content = depset([executable]), kind = "first_party", do_not_merge = True),
        describe.entry(name = "rules_js#node", content = runtime, kind = "foundation", rank = describe.RANK_FOUNDATION),
    ]
    if payload:
        add.append(_entry("npm_payload", depset(payload), "third_party"))
    if links:
        add.append(_entry("npm_links", depset(links), "third_party"))
    if sources:
        add.append(_entry("first_party", depset(sources), "first_party"))
    return describe.node(add = add, merge_from = merges, executable_group = target.label)

binary_describer = describe.make_describer_rule(describe = _binary)
library_describer = describe.make_describer_rule(describe = _library)
link_describer = describe.make_describer_rule(describe = _link)
store_describer = describe.make_describer_rule(describe = _store)
