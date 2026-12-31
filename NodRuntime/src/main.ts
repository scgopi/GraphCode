#!/usr/bin/env bun
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { createInterface } from "node:readline";
import { parseArgs } from "node:util";
import { claudeExecutable, copilotRuntime } from "./agentRuntimes";
import { AntigravityEngine } from "./antigravityEngine";
import { ClaudeEngine } from "./claudeEngine";
import { ControlSocket } from "./controlSocket";
import { CodexEngine } from "./codexEngine";
import { CopilotEngine } from "./copilotEngine";
import { anthropicAPIKey, githubToken, hostCopilotEnvironment } from "./credentials";
import type { Engine } from "./engine";
import { readBrief } from "./brief";
import { EventLog } from "./eventLog";
import { homedir } from "node:os";
import { homePlace, instructionRows } from "./homeWords";
import { engineState, isInstalledKind, programs, type InstalledEngine, type InstalledEngineOptions, type InstalledKind } from "./installedEngine";
import { listed } from "./level";
import { applyWhole, FIRST_MS, firstTurnWait, keep, readLoginVariables, takeVariables } from "./loginVariables";
import { loadProjectMcpServers } from "./mcpServers";
import { failureSinceStart } from "./past";
import { PresenceReporter } from "./presence";
import { program } from "./program";
import { Successor, takeHanded } from "./successor";
import { comesAlong, contextNamed, takeContext } from "./contextSize";
import { efforts, type NodContext, type NodEffort, type NodEngineKind } from "./protocol";
import { NodRuntime, type LoopType } from "./runtime";
import { isEngineKind, isHost, loadSettings, settingsFor, supportDirectory, type NodSettings } from "./settings";
import { StartTimes } from "./startTimes";
import { Transcript } from "./transcript";

const USAGE = `graphcode-nod --node <uuid> --cwd <dir> [--engine claude|copilot|codex|opencode|antigravity] [--model <id>] [--level low|medium|high|xhigh|max]
              [--loop-type main|goal|timed|turn|composite] [--goal-file <path>]
              [--briefing <path>] [--resume <conversation-id>] [--inherit <brief.json>] [--side-chat <brief.json>]
              [--prompt <text>] [--unattended]
graphcode-nod -p <prompt> [--engine claude|copilot|codex|opencode|antigravity] [--model <id>]   # - reads the prompt from the input
graphcode-nod --list-models [--engine claude|copilot]     # JSON: the models this account may use, their levels, and what is left of its plan
graphcode-nod --program     # which Nod this is, as in the sessionStarted of its chats
graphcode-nod --login-variables     # JSON: what the login shell sets, for the launcher to hand on; keeps a copy without secrets
graphcode-nod --engines     # JSON: the installed programs Nod can run, whether they are signed in, and their models
graphcode-nod --instructions  # JSON: the person's instruction files, whether they are there, and what is wrong with one`;

const loopTypes = new Set(["main", "goal", "timed", "turn", "composite"]);

/** Claude Code's config directory: Nod's own, beside the per-node state directories. */
function claudeConfigDirectory(): string {
  const state = process.env.NOD_STATE;
  return state ? join(dirname(state), "claude") : join(supportDirectory(), "nod", "claude");
}

/** The installed programs this build can run. */
const installed: Partial<Record<InstalledKind, (options: InstalledEngineOptions) => InstalledEngine>> = {
  codex: (options) => new CodexEngine(options),
  antigravity: (options) => new AntigravityEngine(options),
};

/** The engine the person chose for this one chat, which the app leaves in its state directory. */
export function chosenEngine(stateDir: string): NodEngineKind | undefined {
  if (isHost()) return undefined;
  const path = join(stateDir, "engine");
  const kind = existsSync(path) ? readFileSync(path, "utf8").trim() : "";
  return isEngineKind(kind) ? kind : undefined;
}

/** The model chosen together with that engine. */
export function chosenModel(stateDir: string): string | undefined {
  const path = join(stateDir, "engine-model");
  return (existsSync(path) && readFileSync(path, "utf8").trim()) || undefined;
}

/** The level chosen together with that engine. */
export function chosenLevel(stateDir: string): NodEffort | undefined {
  const path = join(stateDir, "engine-level");
  return existsSync(path) ? levelNamed(readFileSync(path, "utf8").trim()) : undefined;
}

/** The context size chosen together with that engine. */
export function chosenContext(stateDir: string): NodContext | undefined {
  const path = join(stateDir, "engine-context");
  return existsSync(path) ? contextNamed(readFileSync(path, "utf8").trim()) : undefined;
}

const levelNamed = (name: string | undefined) => efforts.find((level) => level === name);

/** The engine this chat's conversation was had with. */
export function conversationEngine(stateDir: string): NodEngineKind | undefined {
  if (isHost()) return undefined;
  try {
    const { engine } = JSON.parse(readFileSync(join(stateDir, "conversation.json"), "utf8")) as { engine?: unknown };
    return isEngineKind(engine) ? engine : undefined;
  } catch {
    return undefined;
  }
}

/** `LoopType.rawValue` in GraphcodeKit, by the word of `--loop-type`. */
const settingsKeys: Record<LoopType, string> = { main: "sketch", goal: "goalBased", timed: "timeBased", turn: "turnBased", composite: "composite" };

/** A host runs Copilot whatever a loop was started with elsewhere, and that engine's model, level and context mean nothing to it. */
export function asked(values: { engine?: string; model?: string; level?: string; context?: string }, settings: NodSettings): { engine: NodEngineKind; model?: string; level?: string; context?: string } {
  const engine = (values.engine ?? settings.engine) as NodEngineKind;
  if (!isHost() || engine === "copilot") return { engine, model: values.model, level: values.level, ...(values.context ? { context: values.context } : {}) };
  return { engine: "copilot" };
}

/** What a chat runs on: what was chosen in it, then where it was, then what it was launched with. */
export function chatStart(stateDir: string, asked: { engine: NodEngineKind; model?: string; level?: string; context?: string }, settings: NodSettings, loopType: LoopType): { engine: NodEngineKind; model?: string; level?: NodEffort; context?: NodContext } {
  const own = chosenEngine(stateDir);
  // A new default is for new chats: one that was started stays where it was.
  const engine = own ?? conversationEngine(stateDir) ?? asked.engine;
  const picked = own ? chosenContext(stateDir) : engine === asked.engine ? contextNamed(asked.context) : undefined;
  // `--model` is named for the engine that was asked for, and means nothing to another one.
  const named = (own && chosenModel(stateDir)) ?? (engine === asked.engine ? asked.model : undefined);
  const model = named ?? settingsFor(settings, engine).modelsByLoopType[settingsKeys[loopType]];
  const context = named ? picked : comesAlong(picked, model);
  return {
    engine,
    model,
    level: own ? chosenLevel(stateDir) : engine === asked.engine ? levelNamed(asked.level) : undefined,
    ...(context ? { context } : {}),
  };
}

export function engineFor(kind: NodEngineKind, options: InstalledEngineOptions = {}): Engine {
  // A host offers GitHub Copilot only, whatever it was asked for.
  if (isHost()) return new CopilotEngine({ cliPath: copilotRuntime(), env: () => hostCopilotEnvironment(), settingsHooks: join(supportDirectory(), "nod", "copilot-hooks") });
  if (isInstalledKind(kind)) {
    const make = installed[kind];
    if (!make) throw new Error(`this version of Nod cannot run ${programs[kind].name}`);
    return make(options);
  }
  if (kind === "copilot") {
    return new CopilotEngine({ githubToken: githubToken(), cliPath: copilotRuntime(), keepsSignIns: process.platform === "darwin", hungServers: join(supportDirectory(), "nod", "copilot-hung-servers.json"), serverTools: join(supportDirectory(), "nod", "copilot-server-tools.json"), settingsHooks: join(supportDirectory(), "nod", "copilot-hooks") });
  }
  return new ClaudeEngine({
    apiKey: anthropicAPIKey(),
    configDir: claudeConfigDirectory(),
    executable: claudeExecutable(),
  });
}

export async function main(argv: string[], makeEngine = engineFor): Promise<number> {
  const handed = takeHanded();
  const { values } = parseArgs({
    args: argv,
    options: {
      node: { type: "string" },
      cwd: { type: "string" },
      engine: { type: "string" },
      model: { type: "string" },
      level: { type: "string" },
      "instead-of": { type: "string" },
      "loop-type": { type: "string" },
      "goal-file": { type: "string" },
      briefing: { type: "string" },
      resume: { type: "string" },
      inherit: { type: "string" },
      "side-chat": { type: "string" },
      prompt: { type: "string" },
      print: { type: "string", short: "p" },
      "list-models": { type: "boolean" },
      engines: { type: "boolean" },
      instructions: { type: "boolean" },
      "login-variables": { type: "boolean" },
      program: { type: "boolean" },
      check: { type: "boolean" },
      unattended: { type: "boolean" },
      "exit-when-idle": { type: "boolean" },
      help: { type: "boolean", short: "h" },
    },
    strict: true,
  });
  if (values.help) {
    process.stdout.write(USAGE + "\n");
    return 0;
  }
  if (values.program || values.check) {
    process.stdout.write(program + "\n");
    return 0;
  }
  if (values["login-variables"]) {
    const found = await readLoginVariables();
    if (!found) return 1;
    keep(found);
    await new Promise((resolve) => process.stdout.write(JSON.stringify(found) + "\n", resolve));
    return 0;
  }
  if (values.engines || values["list-models"] || values.print !== undefined) await takeVariables();
  const settings = loadSettings();
  let latestSettings = settings;
  const needsPerson = isInstalledKind(settings.engine) && programs[settings.engine].answersOnlyInChats;
  const request = asked({ engine: values.engine ?? (needsPerson && values.print !== undefined ? settings.loopEngine : undefined), model: values.model, level: values.level, context: takeContext() }, settings);
  const engineKind = request.engine;
  if (!isEngineKind(engineKind)) throw new Error(`unknown engine ${engineKind}`);

  if (values.instructions) {
    const support = supportDirectory();
    process.stdout.write(JSON.stringify({ instructions: instructionRows({ home: homedir(), support }, settings.instructions) }) + "\n");
    return 0;
  }

  if (values.engines) {
    const states = Object.entries(isHost() ? {} : installed).map(async ([kind, make]) => {
      const engine = make({});
      return engineState(kind as InstalledKind, () => engine.listModels()).finally(() => engine.close());
    });
    process.stdout.write(JSON.stringify({ engines: await Promise.all(states) }) + "\n");
    return 0;
  }

  if (values["list-models"]) {
    const engine = makeEngine(engineKind);
    try {
      const models = engine.listModels ? await engine.listModels() : undefined;
      process.stdout.write(JSON.stringify({ engine: engineKind, ...listed(models), ...(engine.planLeft ? { planLeft: engine.planLeft } : {}) }) + "\n");
      return 0;
    } finally {
      await engine.close();
    }
  }

  if (values.print !== undefined) {
    // Read from the input, so a change to describe is not in the list of processes.
    const prompt = values.print === "-" ? readFileSync(0, "utf8") : values.print;
    const engine = makeEngine(engineKind);
    try {
      const answer = await engine.ask(prompt, request.model);
      process.stdout.write(answer.endsWith("\n") ? answer : answer + "\n");
      return 0;
    } finally {
      await engine.close();
    }
  }

  const nodeID = values.node ?? process.env.NOD_NODE_ID;
  if (!nodeID || !values.cwd) throw new Error(`--node (or NOD_NODE_ID) and --cwd are required\n${USAGE}`);
  const loopType = (values["loop-type"] ?? "main") as LoopType;
  if (!loopTypes.has(loopType)) throw new Error(`unknown loop type ${loopType}`);
  const cwd = resolve(values.cwd);
  // The launcher always sets NOD_STATE; a launch may not carry GRAPHCODE_SUPPORT_DIR.
  const stateDir = process.env.NOD_STATE || join(supportDirectory(), "nod", nodeID);
  mkdirSync(stateDir, { recursive: true });
  const leaving = join(stateDir, "handover");
  const running = join(stateDir, "running");
  const times = new StartTimes(stateDir);
  times.mark("nodUp");

  const log = new EventLog(join(stateDir, "events.jsonl"));
  const transcript = new Transcript((text) => process.stdout.write(text));
  log.onRecord((record) => transcript.render(record));
  const variables = await takeVariables({ onWait: () => log.append({ type: "activity", line: "Waiting for your login shell" }) });
  times.variables = variables.from;
  if (variables.from === "shell") times.mark("shellDone");
  if (variables.from === "none") log.append({ type: "activity", line: "Your login shell has not answered yet, so Nod starts without your own settings from it" });
  const presence = new PresenceReporter(process.env.ZMX_SESSION);
  const { engine: chosen, model, level, context } = chatStart(stateDir, request, settings, loopType);
  const forEngine = (settings: NodSettings): NodSettings => settingsFor(settings, chosen);
  const engine = makeEngine(chosen, { unattended: values.unattended ?? loopType === "timed" });
  const runtime = new NodRuntime({
    nodeID,
    cwd,
    stateDir,
    loopType,
    settings: forEngine(settings),
    engine,
    log,
    presence,
    model,
    level,
    context,
    goal: values["goal-file"] ? readFileSync(values["goal-file"], "utf8") : undefined,
    briefing: values.briefing ? readFileSync(values.briefing, "utf8") : undefined,
    homePlace: homePlace(stateDir),
    resume: values.resume,
    inherit: values.inherit && !values.resume ? readBrief(values.inherit) : undefined,
    sideChat: values["side-chat"] ? readBrief(values["side-chat"]) : undefined,
    unattended: values.unattended || undefined,
    projectPath: process.env.NOD_PROJECT_PATH || undefined,
    currentSettings: () => forEngine((latestSettings = loadSettings(undefined, latestSettings))),
    messagesOtherLoops: () => loadSettings(undefined, latestSettings).messagesOtherLoops,
    mcpServers: loadProjectMcpServers(cwd, settings.disabledMCPServers),
    times,
    mayRenew: variables.later !== undefined,
    handed,
    // The app owns a side chat and ends it itself.
    successor: values["side-chat"] || values["exit-when-idle"] ? undefined : new Successor(argv),
    onLeaving: async () => {
      // Who finds nobody at the socket waits, and does not start this chat anew.
      writeFileSync(leaving, String(process.pid));
      process.stdin.pause();
      return control.quiet();
    },
    onStaying: async () => {
      await control.listen();
      rmSync(leaving, { force: true });
      process.stdin.resume();
    },
  });
  const control = new ControlSocket(join(stateDir, "control.sock"), (command, id) => runtime.handle(command, id));
  await control.listen();
  rmSync(leaving, { force: true });

  let closing = false;
  const shutdown = async (code: number) => {
    if (closing) return;
    closing = true;
    // Left behind by a crash alone: graphcoded starts a loop again only when this names its process.
    rmSync(running, { force: true });
    // An engine that was ended together with this process never answers. What has to outlive it
    // is saved, and a late write would go over that of the next process.
    setTimeout(() => process.exit(code), 3000);
    times.write();
    await runtime.close().catch(() => {});
    await control.close().catch(() => {});
    process.exit(code);
  };
  process.on("SIGTERM", () => void shutdown(0));
  process.on("SIGHUP", () => void shutdown(0));
  // Ctrl-C in an attached terminal stops the turn first, as Esc does in the chat pane.
  process.on("SIGINT", () => void (runtime.isBusy ? runtime.stop() : shutdown(0)));
  writeFileSync(running, String(process.pid));

  if (variables.later) {
    const answered = variables.later.then((found) => {
      if (!found || closing) return;
      times.mark("shellDone");
      void runtime.renewEngine(() => (applyWhole(found, variables.names ?? []) ? { mcpServers: loadProjectMcpServers(cwd, settings.disabledMCPServers) } : undefined));
    });
    const isAlone = values.unattended ?? loopType === "timed";
    const wait = firstTurnWait(variables, isAlone);
    const isGiven = variables.from === "given";
    runtime.holdFirstTurn(answered, wait, isGiven, isGiven ? Math.max(wait, FIRST_MS) : wait);
  }
  if (values["instead-of"] && !values.resume) {
    log.append({ type: "failure", kind: "engineError", message: `The model picked for this loop, ${values["instead-of"]}, cannot be used now, so it starts on ${model ?? "the provider's own choice"} instead. You can change it in the model menu.` });
  }
  try {
    await runtime.start(values.prompt);
  } catch (error) {
    // Whoever started Nod tries again, so the same reason comes several times.
    const message = `Nod could not open this chat: ${error instanceof Error ? error.message : String(error)}`;
    if (failureSinceStart(log.path) !== message) log.append({ type: "failure", kind: "engineError", message });
    throw error;
  }

  // A plain line typed into the PTY — a `.message` edge, `graphcode node send` — is a
  // queued send, so every existing way of talking to a loop reaches Nod unchanged.
  if (values["side-chat"]) {
    // The app owns a side chat and holds this pipe open, so its end is the app's end too.
    process.stdin.on("end", () => void shutdown(0)).on("error", () => void shutdown(0)).resume();
  } else if (!values["exit-when-idle"]) {
    const lines = createInterface({ input: process.stdin, terminal: false });
    lines.on("line", (line) => {
      const text = line.trim();
      if (text) runtime.send(text, "queue");
    });
  }

  if (values["exit-when-idle"]) {
    await runtime.whenIdle();
    await shutdown(0);
  }
  return await new Promise<number>(() => {});
}

if (import.meta.main) {
  main(process.argv.slice(2)).then(
    (code) => process.exit(code),
    (error) => {
      process.stderr.write(`graphcode-nod: ${error instanceof Error ? error.message : String(error)}\n`);
      process.exit(1);
    },
  );
}
