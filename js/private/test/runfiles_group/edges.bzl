"""Verify forwarding, edge selection and the ownership of equivalent mappings."""

load("@rules_runfiles_group//runfiles_group:describe.bzl", "describe")
load("@rules_runfiles_group//runfiles_group:identity_packager.bzl", "RunfilesGroupIdentityInfo", "runfiles_groups_identity_aspect")
load("@rules_runfiles_group//runfiles_group:packager.bzl", "packager")
load("//js:providers.bzl", "js_info")

def _asset(ctx):
    # Both opaque edges contribute their own file and independently construct
    # the same mappings to a shared file. data_runfiles must never enter JS.
    source = ctx.file.src
    common = ctx.file.shared
    return [DefaultInfo(
        files = depset([source]),
        default_runfiles = ctx.runfiles(
            files = [source, common],
            symlinks = {"shared.json": common, ctx.label.name + ".json": source},
            root_symlinks = {"root.json": common},
        ),
        data_runfiles = ctx.runfiles(files = [ctx.file.unused]),
    )]

asset = rule(
    implementation = _asset,
    attrs = {
        "src": attr.label(allow_single_file = True),
        "shared": attr.label(allow_single_file = True),
        "unused": attr.label(allow_single_file = True),
    },
)

def _foreign(ctx):
    # js_library.deps merges only default_runfiles here. Unconditional
    # synthesis of the dependency's default outputs would add unused.json.
    # This foreign producer also re-exports npm without an OutputGroupInfo.
    # Its own groups and the underlying npm partition must both survive.
    extra = ctx.actions.declare_file("generated.cjs")
    ctx.actions.write(extra, "module.exports = 42;")
    return [
        DefaultInfo(
            files = depset([ctx.file.unused]),
            runfiles = ctx.runfiles(
                files = [ctx.file.src],
                root_symlinks = {"foreign.json": ctx.file.src},
            ).merge(ctx.attr.npm[DefaultInfo].default_runfiles),
        ),
        js_info(target = ctx.label, sources = depset([extra]), transitive_sources = depset([extra])),
    ]

def _describe_foreign(target, ctx):
    return describe.node(add = [
        describe.entry(name = "example#payload", content = depset([ctx.rule.file.src]), kind = "foundation", rank = -500, do_not_merge = True),
        describe.entry(name = target.label, content = ctx.runfiles(root_symlinks = {"foreign.json": ctx.rule.file.src}), kind = "third_party", rank = 701),
    ])

foreign_hint = describe.make_describer_rule(describe = _describe_foreign)

foreign_data = rule(
    implementation = _foreign,
    attrs = {
        "src": attr.label(allow_single_file = True),
        "unused": attr.label(allow_single_file = True),
        "npm": attr.label(mandatory = True),
        "_aspect_rule_hints": attr.label_list(default = [Label("//js/private/test/runfiles_group:foreign_hint")]),
        "_runfiles_group_attrs": attr.string_list(default = ["npm"]),
    },
)

def _edge_test(ctx):
    baseline = None
    for binary in ctx.attr.binaries:
        result = packager.finalize(ctx, binary[RunfilesGroupIdentityInfo], packager.IDENTITY_OPS, aspect_hints = [])
        groups = {g.name: packager.runfiles(ctx, g.handle) for g in result.groups}
        for script in binary[OutputGroupInfo].launcher_js.to_list():
            if script not in groups[binary.label].files.to_list():
                fail("the generated JS launcher belongs with the executable")
        for dep in ctx.attr.assets:
            (source,) = dep[DefaultInfo].files.to_list()
            if dep.label not in groups or source not in groups[dep.label].files.to_list():
                fail("missing opaque edge {}".format(dep.label))
        (foreign,) = [g for g in result.groups if g.name == "example#payload"]
        if foreign.kind != "foundation" or foreign.rank != -500 or not foreign.do_not_merge or packager.files(foreign.handle).to_list() != [ctx.file.foreign]:
            fail("lost the foreign producer's file or metadata")
        (route,) = [g for g in result.groups if g.name == ctx.attr.dependency.label]
        if route.kind != "third_party" or route.rank != 701 or packager.files(route.handle).to_list():
            fail("extra default outputs or JsInfo sources changed the foreign group")
        if [s.path for s in groups[ctx.attr.dependency.label].root_symlinks.to_list()] != ["foreign.json"]:
            fail("lost the foreign producer's link")
        ownership = {}
        for name, rf in groups.items():
            if name == binary.label:
                continue
            for f in rf.files.to_list():
                if f in ownership:
                    fail("unexpected file {}".format(f))
                ownership[f] = name
            for component, links in [("root", rf.root_symlinks), ("workspace", rf.symlinks)]:
                for link in links.to_list():
                    key = (component, link.path, link.target_file)
                    if ownership.setdefault(key, name) != name:
                        fail("shared mapping in multiple groups: {}".format(link.path))
        if not any([type(f) == "File" and f.basename == "generated.cjs" for f in ownership]):
            fail("missing selected transitive JsInfo source")
        if binary.label == ctx.attr.with_outputs.label:
            if ctx.file.unused not in ownership:
                fail("data must also include the foreign default output")
            continue
        if ctx.file.unused in ownership:
            fail("deps must not add the foreign default output")
        if baseline != None and baseline != ownership:
            fail("reversing the edges changed ownership")
        baseline = ownership
    return [AnalysisTestResultInfo(success = True, message = "")]

edge_test = rule(
    implementation = _edge_test,
    analysis_test = True,
    attrs = {
        "binaries": attr.label_list(aspects = [runfiles_groups_identity_aspect]),
        "assets": attr.label_list(),
        "foreign": attr.label(allow_single_file = True),
        "dependency": attr.label(),
        "with_outputs": attr.label(),
        "unused": attr.label(allow_single_file = True),
    },
)

def _shared_copy_test(ctx):
    baseline = None
    expected = "rules_js#sources/{}".format(ctx.attr.owner.label)
    for binary in ctx.attr.binaries:
        plan = packager.finalize(ctx, binary[RunfilesGroupIdentityInfo], packager.IDENTITY_OPS, aspect_hints = [])
        claims = [
            (g.name, f)
            for g in plan.groups
            for f in packager.files(g.handle).to_list()
            if f.basename == "shared.json"
        ]
        if len(claims) != 2 or claims[0][1].path != claims[1][1].path or claims[0][1].owner == claims[1][1].owner:
            fail("expected two owners of the same generated output, got {}".format(claims))
        if any([name != expected for name, _ in claims]):
            fail("{}: shared action ownership changed with dependency order: {}".format(binary.label, claims))
        (owner,) = [g for g in plan.groups if g.name == expected]
        paths = [f.short_path for f in packager.files(owner.handle).to_list()]
        if baseline != None and paths != baseline:
            fail("shared group order changed with dependency order")
        baseline = paths
    return [AnalysisTestResultInfo(success = True, message = "")]

shared_copy_test = rule(
    implementation = _shared_copy_test,
    analysis_test = True,
    attrs = {
        "binaries": attr.label_list(aspects = [runfiles_groups_identity_aspect]),
        "owner": attr.label(),
    },
)

def _mapped_directory(ctx):
    if ctx.attr.as_files:
        return [DefaultInfo(runfiles = ctx.runfiles(files = [ctx.file.directory, ctx.file.file]))]
    path = ctx.label.package + "/mapped/dir"
    return [DefaultInfo(runfiles = ctx.runfiles(symlinks = {
        path: ctx.file.directory,
        path + "/sample.py": ctx.file.file,
    }))]

mapped_directory = rule(
    implementation = _mapped_directory,
    attrs = {
        "as_files": attr.bool(),
        "directory": attr.label(allow_single_file = True),
        "file": attr.label(allow_single_file = True),
    },
)

def _explicit_inits(ctx):
    # The Python supplier remains attached even when every initializer
    # requested by this edge is already present.
    rf = ctx.attr.binary[DefaultInfo].default_runfiles
    links = ctx.runfiles(symlinks = {p: ctx.file.init for p in rf.empty_filenames.to_list()})
    rf = links if ctx.attr.links_only else rf.merge(links)
    if rf.empty_filenames:
        fail("expected all initializers to be explicit")
    return [DefaultInfo(runfiles = rf)]

explicit_inits = rule(
    implementation = _explicit_inits,
    attrs = {
        "binary": attr.label(),
        "init": attr.label(allow_single_file = True),
        "links_only": attr.bool(),
    },
)

def _supplier_test(ctx):
    binary = ctx.attr.binary
    info = binary[RunfilesGroupIdentityInfo]
    ordinary = binary.label.name.startswith("files_")
    parent = ctx.label.package + ("/legacy" if ordinary else "/mapped")
    hidden = parent + ("/sample.py" if ordinary else "/dir/sample.py")
    if ctx.file.activate:
        ordinary = True
        parent = ctx.label.package + "/extra"
        hidden = parent + "/tree/value.json"
    if parent + "/__init__.py" not in binary[DefaultInfo].default_runfiles.empty_filenames.to_list():
        fail("fixture must synthesize an initializer above the redundant mapping")
    for part in info.owned.to_list() + info.shared.to_list():
        handles = [handle for _, handle in part.pieces.to_list()] if part.pieces else [part.handle]
        for handle in handles:
            rf = packager.runfiles(ctx, handle)
            paths = [f.short_path for f in rf.files.to_list()] if ordinary else [s.path for s in rf.symlinks.to_list()]
            if ctx.file.activate:
                rf = rf.merge(ctx.runfiles(files = [ctx.file.activate]))
                if parent + "/__init__.py" not in rf.empty_filenames.to_list():
                    continue
            if rf.empty_filenames and hidden not in paths:
                return [AnalysisTestResultInfo(success = True, message = "")]
    return [AnalysisTestResultInfo(success = False, message = "the initializer supplier must be separable from the masked mapping")]

supplier_test = rule(
    implementation = _supplier_test,
    analysis_test = True,
    attrs = {
        "activate": attr.label(allow_single_file = True),
        "binary": attr.label(aspects = [runfiles_groups_identity_aspect]),
    },
)

def _init_overlay(ctx):
    path = ctx.workspace_name + "/" + ctx.label.package + "/mapped/__init__.py"
    return [DefaultInfo(runfiles = ctx.runfiles(root_symlinks = {path: ctx.file.init}))]

init_overlay = rule(
    implementation = _init_overlay,
    attrs = {"init": attr.label(allow_single_file = True)},
)

def _overlay_test(ctx):
    binary = ctx.attr.binary
    rf = binary[DefaultInfo].default_runfiles
    expected = [(link.path, link.target_file) for link in rf.root_symlinks.to_list()]
    if not expected or ctx.label.package + "/mapped/__init__.py" not in rf.empty_filenames.to_list():
        fail("fixture must have both a root link and a provisional initializer")
    plan = packager.finalize(ctx, binary[RunfilesGroupIdentityInfo], packager.IDENTITY_OPS, aspect_hints = [])
    links = [
        (link.path, link.target_file)
        for group in plan.groups
        for link in packager.runfiles(ctx, group.handle).root_symlinks.to_list()
    ]
    return [AnalysisTestResultInfo(success = links == expected, message = "the provisional initializer must not displace the real root link")]

overlay_test = rule(
    implementation = _overlay_test,
    analysis_test = True,
    attrs = {"binary": attr.label(aspects = [runfiles_groups_identity_aspect])},
)

def _merged(ctx):
    return [DefaultInfo(runfiles = ctx.runfiles().merge_all([dep[DefaultInfo].default_runfiles for dep in ctx.attr.deps]))]

merged = rule(
    implementation = _merged,
    attrs = {"deps": attr.label_list()},
)
