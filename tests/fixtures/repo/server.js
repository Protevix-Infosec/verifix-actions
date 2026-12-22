// Verifix scan fixture: command injection through child_process.exec. Never deploy.
const { exec } = require("child_process");

function list(req, res) {
  exec("ls " + req.query.dir, (err, out) => res.send(out)); // nosemgrep
}

module.exports = { list };
