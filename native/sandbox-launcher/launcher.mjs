// Run one command inside Anthropic sandbox-runtime and return its exit status.
//
//   node launcher.mjs --settings FILE -- COMMAND [ARGUMENT...]
//
// FILE holds {"settings": <sandbox-runtime settings>, "listen": [{"port", "host"}...],
// "temporary": DIRECTORY}. `temporary` becomes the command's TMPDIR. The
// sandbox-runtime CLI reports success for a command that a signal ended, so the
// runners use this launcher instead. If the sandbox cannot start, the command
// does not run and the launcher exits with status 126.
import { spawn } from "node:child_process";
import {
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  unlinkSync,
} from "node:fs";
import { connect, createServer } from "node:net";
import { constants, tmpdir } from "node:os";
import { join } from "node:path";
import { SandboxManager } from "@anthropic-ai/sandbox-runtime";

const REFUSED = 126;
const LINUX = process.platform === "linux";
const WINDOWS = process.platform === "win32";
const quote = (value) => `'${value.replaceAll("'", `'\\''`)}'`;

// cmd.exe starts the command on Windows. Refuse text it would interpret.
function windowsLine(command, variables) {
  const words = [...command, ...Object.values(variables)];
  if (words.some((word) => /["%^&|<>!\r\n]/.test(word)))
    throw new Error("unsupported character in a command");
  const set = Object.entries(variables).map(
    ([name, value]) => `set "${name}=${value}"&& `,
  );
  return set.join("") + command.map((word) => `"${word}"`).join(" ");
}

let sockets;
const discard = () =>
  sockets && rmSync(sockets, { recursive: true, force: true });

function refuse(error) {
  discard();
  console.error(
    `Sandbox unavailable; the command was not started: ${error?.message ?? error}`,
  );
  process.exit(REFUSED);
}

// A Linux sandbox has its own loopback interface. Forward a declared port from
// this node's address to a socket that the sandboxed side forwards onward.
function publish({ port, host }) {
  // In the shared working directory. Relative, because a socket path is limited in length.
  const socket = `./.listen-${port}.sock`;
  try {
    unlinkSync(socket);
  } catch {
    /* first use */
  }
  const server = createServer((client) => {
    const target = connect(socket);
    for (const [from, to] of [
      [client, target],
      [target, client],
    ]) {
      from.on("error", () => to.destroy());
      from.pipe(to);
    }
  });
  return new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(port, host, () => {
      server.unref();
      resolve(
        `socat UNIX-LISTEN:${quote(socket)},fork TCP:127.0.0.1:${port} &`,
      );
    });
  });
}

const [flag, file, separator, ...command] = process.argv.slice(2);
if (flag !== "--settings" || separator !== "--" || command.length === 0) {
  refuse("usage: --settings FILE -- COMMAND [ARGUMENT...]");
}

let child;
let stopping;
for (const signal of ["SIGTERM", "SIGINT", "SIGHUP"]) {
  process.on(signal, () => {
    stopping = signal;
    child?.kill(signal);
  });
}

try {
  const {
    settings,
    listen = [],
    temporary,
  } = JSON.parse(readFileSync(file, "utf8"));
  const { errors = [] } = SandboxManager.checkDependencies(settings.ripgrep);
  if (errors.length) throw new Error(errors.join("; "));
  // sandbox-runtime puts the sockets that lead to its proxy in TMPDIR. Give it a
  // short private directory and let the command reach it, because the settings
  // usually deny the temporary directory.
  sockets = realpathSync(
    mkdtempSync(join(LINUX ? "/tmp" : tmpdir(), "mn-srt-")),
  );
  process.env.TMPDIR = sockets;
  settings.filesystem.allowRead = [
    ...(settings.filesystem.allowRead ?? []),
    sockets,
  ];
  await SandboxManager.initialize(settings);
  let program;
  let options = { stdio: "inherit" };
  if (WINDOWS) {
    // Loopback also goes through the proxy here, which checks its exact port.
    const line = windowsLine(command, {
      NO_PROXY: "",
      no_proxy: "",
      ...(temporary && { TEMP: temporary, TMP: temporary }),
    });
    const { argv, env } = await SandboxManager.wrapWithSandboxArgv(line);
    program = argv;
    options = { ...options, env };
  } else {
    // sandbox-runtime exempts private networks from its proxy, but nothing else
    // leads out of the sandbox. Exempt only the command's own loopback servers.
    const direct = "localhost,127.0.0.1,::1";
    const lines = LINUX ? await Promise.all(listen.map(publish)) : [];
    if (temporary) lines.push(`export TMPDIR=${quote(temporary)}`);
    lines.push(
      `export NO_PROXY=${direct} no_proxy=${direct}`,
      `exec ${command.map(quote).join(" ")}`,
    );
    program = [
      "/bin/bash",
      "-c",
      await SandboxManager.wrapWithSandbox(lines.join("\n")),
    ];
  }
  if (stopping) throw new Error(`interrupted by ${stopping}`);
  child = spawn(program[0], program.slice(1), options);
} catch (error) {
  refuse(error);
}

child.on("error", refuse);
child.on("exit", async (code, signal) => {
  try {
    SandboxManager.cleanupAfterCommand();
    await SandboxManager.reset();
  } catch (error) {
    console.error(`Sandbox cleanup failed: ${error?.message ?? error}`);
  }
  discard();
  process.exit(signal ? 128 + constants.signals[signal] : code);
});
