const assert = require("node:assert/strict");
const { JSONPath } = require("jsonpath-plus");
const read = path => require(process.cwd() + "/" + path + ".json");
assert.deepEqual(read("alpha"), require("./alpha.json"));
assert.deepEqual(read("beta"), require("./beta.json"));
assert.deepEqual(read("shared"), require("./shared.json"));
assert.deepEqual(read("../root"), require("./shared.json"));
assert.deepEqual(read("../foreign"), require("./foreign.json"));
console.log(JSONPath({path: "$.value", json: read("alpha")})[0] + read("beta").value);
