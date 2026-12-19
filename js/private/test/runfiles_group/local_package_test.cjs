const assert = require("node:assert/strict");
const { JSONPath } = require("jsonpath-plus");
assert.deepEqual(JSONPath({ path: "$.answer", json: require("local-lib/local.cjs") }), [42]);
assert.equal(require("@workspace/packed/local.cjs").answer, 42);
