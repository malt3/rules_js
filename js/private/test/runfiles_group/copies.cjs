const assert = require("node:assert/strict");
assert.equal(require("./alpha.json").value + require("./beta.json").value, 42);
assert.equal(require("./shared.json").value, 4);
