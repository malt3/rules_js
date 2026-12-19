const assert = require("node:assert/strict");
const { existsSync } = require("node:fs");
const { join } = require("node:path");
const dir = existsSync(join(__dirname, "mapped")) ? "mapped/dir" : "legacy";
for (const [path, expected] of [
    ["__init__.py", true],
    [dir + "/sample.py", true],
    ["mapped/__init__.py", false],
    [dir + "/__init__.py", false],
]) {
    assert.equal(existsSync(join(__dirname, path)), expected, path);
}
