const assert = require("node:assert/strict");
const { existsSync } = require("node:fs");
const { join } = require("node:path");
if (existsSync(join(__dirname, "extra/tree/value.json"))) {
    assert(existsSync(join(__dirname, "extra/__init__.py")));
    assert(!existsSync(join(__dirname, "extra/tree/__init__.py")));
    return;
}
const dir = existsSync(join(__dirname, "mapped")) ? "mapped/dir" : "legacy";
for (const [path, expected] of [
    ["__init__.py", true],
    [dir + "/sample.py", true],
    ["mapped/__init__.py", false],
    [dir + "/__init__.py", false],
]) {
    assert.equal(existsSync(join(__dirname, path)), expected, path);
}
