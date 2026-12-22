// Verifix scan fixture: command injection through child_process.exec. Never deploy.
// tests/e2e.sh asserts the finding on line 6: keep it stable.
const cp = require("child_process");

function list(req, res) {
  cp.exec("ls " + req.query.dir, (err, out) => res.send(out)); // nosemgrep
}

module.exports = { list };
