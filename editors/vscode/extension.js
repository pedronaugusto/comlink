// Starts comlink, the language server bay installs, for Zig documents. Nothing else: no server
// is bundled, downloaded or built here.
const vscode = require("vscode");
const { LanguageClient } = require("vscode-languageclient/node");

let client;

function serverOptions() {
  const settings = vscode.workspace.getConfiguration("comlink");
  const args = [];
  for (const [setting, flag] of [["zig", "--zig"], ["bay", "--bay"]]) {
    const value = settings.get(setting);
    if (value) args.push(flag, value);
  }
  return { command: settings.get("path") || "comlink", args };
}

async function start(context) {
  client = new LanguageClient("comlink", "comlink", serverOptions(), {
    documentSelector: [{ scheme: "file", language: "zig" }],
  });
  try {
    await client.start();
  } catch (err) {
    const choice = await vscode.window.showErrorMessage(
      `comlink did not start (${err.message}). Install it with \`bay install git+ssh://git@github.com/pedronaugusto/comlink\`, or set comlink.path.`,
      "Open settings",
    );
    if (choice) vscode.commands.executeCommand("workbench.action.openSettings", "comlink.path");
  }
}

async function stop() {
  if (client) await client.stop().catch(() => {});
  client = undefined;
}

async function activate(context) {
  context.subscriptions.push(
    vscode.commands.registerCommand("comlink.restart", async () => {
      await stop();
      await start(context);
    }),
    vscode.workspace.onDidChangeConfiguration(async (change) => {
      if (!change.affectsConfiguration("comlink")) return;
      await stop();
      await start(context);
    }),
  );
  await start(context);
}

function deactivate() {
  return stop();
}

module.exports = { activate, deactivate };
