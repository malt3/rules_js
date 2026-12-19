const assert = require("node:assert/strict");
const { JSONPath } = require("jsonpath-plus");
assert.deepEqual(JSONPath({path: "$.answer", json: require("./local.cjs")}), [42]);
console.log("Resolved jsonpath-plus and local.cjs");
