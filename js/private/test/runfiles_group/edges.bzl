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
    return [
        DefaultInfo(
            files = depset([ctx.file.unused]),
            runfiles = ctx.runfiles(
                files = [ctx.file.src],
                root_symlinks = {"foreign.json": ctx.file.src},
            ).merge(ctx.attr.npm[DefaultInfo].default_runfiles),
        ),
        js_info(target = ctx.label),
    ]

def _describe_foreign(_target, ctx):
    return describe.node(add = [
        describe.entry(name = "example#payload", content = depset([ctx.rule.file.src]), kind = "foundation", rank = -500, do_not_merge = True),
        describe.entry(name = "example#route", content = ctx.runfiles(root_symlinks = {"foreign.json": ctx.rule.file.src})),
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
        if [s.path for s in groups["example#route"].root_symlinks.to_list()] != ["foreign.json"]:
            fail("lost the foreign producer's link")
        ownership = {}
        for name, rf in groups.items():
            if name == binary.label:
                continue
            for f in rf.files.to_list():
                if f == ctx.file.unused or f in ownership:
                    fail("unexpected file {}".format(f))
                ownership[f] = name
            for component, links in [("root", rf.root_symlinks), ("workspace", rf.symlinks)]:
                for link in links.to_list():
                    key = (component, link.path, link.target_file)
                    if ownership.setdefault(key, name) != name:
                        fail("shared mapping in multiple groups: {}".format(link.path))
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
        "unused": attr.label(allow_single_file = True),
    },
)
