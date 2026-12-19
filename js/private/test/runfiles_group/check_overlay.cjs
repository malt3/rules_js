const assert = require("node:assert/strict");
const { existsSync, readFileSync } = require("node:fs");
const { join } = require("node:path");

assert.deepEqual(
    readFileSync(join(__dirname, "mapped/__init__.py")),
    readFileSync(join(__dirname, "legacy_python.py")),
);
assert(existsSync(join(__dirname, "mapped/dir/sample.py")));
assert(!existsSync(join(__dirname, "mapped/dir/__init__.py")));
