"""Inspect artifacts materialized by the stock packaging aspect."""

load("@rules_runfiles_group//runfiles_group:identity_packager.bzl", "RunfilesGroupIdentityInfo", "runfiles_groups_identity_aspect")
load("@rules_runfiles_group//runfiles_group:packager.bzl", "packager")
load("@rules_runfiles_group//runfiles_group:providers.bzl", "RunfilesGroupInfo")
load("//js:providers.bzl", "JsInfo", "js_info")

_NODE_TOOLCHAIN = "@rules_nodejs//nodejs:runtime_toolchain_type"

def _test(ctx):
    binary = ctx.attr.binary
    if RunfilesGroupInfo in binary or RunfilesGroupInfo in ctx.attr.link:
        fail("ordinary rule emitted RunfilesGroupInfo")
    result = packager.finalize(ctx, binary[RunfilesGroupIdentityInfo], packager.IDENTITY_OPS, aspect_hints = [])
    groups = {g.name: packager.files(g.handle).to_list() for g in result.groups}
    if result.executable_group != binary.label:
        fail("unexpected executable group: {}".format(result.executable_group))
    first_party = {f: True for g in result.groups if g.kind == "first_party" and g.name != binary.label for f in groups[g.name]}
    for source in ctx.files.sources:
        if source not in first_party:
            fail("missing first-party file {}".format(source))
    if ctx.attr.workspace_link:
        (workspace,) = ctx.attr.workspace_link[OutputGroupInfo].package_directory.to_list()
        if workspace not in groups.get("rules_js#workspace_npm/{}".format(workspace.owner), []):
            fail("missing workspace package {}".format(workspace))
    link = ctx.attr.link
    direct_link = [f for f in link[DefaultInfo].files.to_list() if f.short_path == "node_modules/jsonpath-plus"]
    if len(direct_link) != 1:
        fail("missing direct npm link")
    (payload,) = link[OutputGroupInfo].package_directory.to_list()

    # The jsonpath-plus package resolves jsep through an internal store link.
    (store_link,) = [
        f
        for f in link[DefaultInfo].default_runfiles.files.to_list()
        if f.dirname == payload.dirname and f.basename == "jsep"
    ]
    for group, file in [
        (binary.label, binary[DefaultInfo].files_to_run.executable),
        ("rules_js#node", ctx.toolchains[_NODE_TOOLCHAIN].nodeinfo.node),
        ("rules_js#npm_payload/{}".format(payload.owner), payload),
        ("rules_js#npm_links/{}".format(direct_link[0].owner), direct_link[0]),
        ("rules_js#npm_links/{}".format(store_link.owner), store_link),
    ]:
        if file not in groups.get(group, []):
            fail("missing {} in {}".format(file, group))
    return [AnalysisTestResultInfo(success = True, message = "")]

membership_test = rule(
    implementation = _test,
    analysis_test = True,
    attrs = {
        "binary": attr.label(aspects = [runfiles_groups_identity_aspect]),
        "link": attr.label(),
        "sources": attr.label_list(allow_files = True),
        "workspace_link": attr.label(),
    },
    toolchains = [_NODE_TOOLCHAIN],
)

def _mapped_data(ctx):
    source = ctx.file.src
    return [DefaultInfo(runfiles = ctx.runfiles(
        files = [ctx.info_file],  # The workspace status file has no owner on Bazel 7.
        symlinks = {"aliased/input": source},
        root_symlinks = {"root-input": source},
    ))]

mapped_data = rule(
    implementation = _mapped_data,
    attrs = {"src": attr.label(allow_single_file = True)},
)

def _opaque_js(ctx):
    src = ctx.attr.src
    return [
        js_info(target = ctx.label, npm_sources = src[JsInfo].npm_sources),
        DefaultInfo(runfiles = src[DefaultInfo].default_runfiles if ctx.attr.export_runfiles else ctx.runfiles()),
    ]

opaque_js = rule(
    implementation = _opaque_js,
    attrs = {
        "src": attr.label(providers = [JsInfo], mandatory = True),
        "export_runfiles": attr.bool(),
    },
)
