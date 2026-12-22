import { describe, expect, mock, test } from "bun:test";
import {
	cpSync,
	existsSync,
	mkdirSync,
	mkdtempSync,
	readdirSync,
	readFileSync,
	rmSync,
	writeFileSync,
} from "node:fs";
import { homedir, tmpdir } from "node:os";
import { dirname, join } from "node:path";

mock.module("@oh-my-pi/pi-coding-agent", () => ({}));
mock.module("@oh-my-pi/pi-coding-agent/config/registry", () => ({
	lookup: (key: string) => ({
		get: (scope: Map<string, unknown>) => scope.get(key) ?? {},
		override: (scope: Map<string, unknown>, value: unknown) => scope.set(key, value),
		clearOverride: (scope: Map<string, unknown>) => scope.delete(key),
	}),
}));
mock.module("@oh-my-pi/pi-tui", () => ({ jsx: () => ({}) }));

const mod = await import("./files/omp-background-mode.ts");
const { checkRepoUnswitched, defaultOmpAgentsPath, defaultOmpRulesPath, parseManifestSegments } = mod;

type ManifestSegment = NonNullable<ReturnType<typeof parseManifestSegments>>[number];

const BACKGROUND_TASK = "openai-codex/gpt-6.2-sol:medium, anthropic/claude-sonnet-5-6:high";
const SONNET_TASK = "anthropic/claude-sonnet-5-6:high, openai-codex/gpt-6.2-sol:medium";
const REAL_NIX_HOME = join(import.meta.dir);
const LIVE_OMP_DIR = join(homedir(), ".omp/agent");
const LIVE_OMP_RULES = defaultOmpRulesPath();
const LIVE_OMP_AGENTS = defaultOmpAgentsPath();

function asciiCompare(a: string, b: string): number {
	return a < b ? -1 : a > b ? 1 : 0;
}

function removeTrailingNewline(text: string): string {
	return text.endsWith("\n") ? text.slice(0, -1) : text;
}

function writeFileEnsureDir(filePath: string, content: string): void {
	mkdirSync(dirname(filePath), { recursive: true });
	writeFileSync(filePath, content, "utf8");
}

function deployOmpFromHome(
	nixHomeDir: string,
	ompDir: string,
	ompRulesPath: string,
	ompAgentsPath: string,
): void {
	const extText = readFileSync(join(nixHomeDir, "files/omp-background-mode.ts"), "utf8");
	writeFileEnsureDir(join(ompDir, "extensions/background-mode.ts"), extText);

	const repoAgentsDir = join(nixHomeDir, "files/agent-instructions/agents");
	const agentNames = readdirSync(repoAgentsDir)
		.filter((name) => name.endsWith(".md"))
		.sort(asciiCompare);
	mkdirSync(join(ompDir, "agents"), { recursive: true });
	for (const name of agentNames) {
		writeFileEnsureDir(join(ompDir, "agents", name), readFileSync(join(repoAgentsDir, name), "utf8"));
	}
	writeFileEnsureDir(ompAgentsPath, agentNames.map((n) => `${n}\n`).join(""));

	const manifestText = readFileSync(join(nixHomeDir, "agent-instruction-segments.nix"), "utf8");
	const segments = parseManifestSegments(manifestText);
	if (!segments) throw new Error("test helper expected valid manifest");

	const cfgBase = readFileSync(join(nixHomeDir, "files/omp-agent-config.yml"), "utf8");
	const policySkills = segments.filter((s) => s.segClass === "onDemand").map((s) => s.name);
	const cfgFull =
		`${removeTrailingNewline(cfgBase)}\n` +
		`skills:\n  ignoredSkills:\n${policySkills.map((n) => `    - ${JSON.stringify(n)}\n`).join("")}` +
		`hindsight:\n  apiUrl: "https://hindsight-api.bhyoo.com"\n  scoping: per-project\n`;
	writeFileEnsureDir(join(ompDir, "config.yml"), cfgFull);

	const ompSegments = segments.filter((s) => s.harnesses.includes("omp"));
	const compose = (cls: ManifestSegment["segClass"]) => {
		const bodies = ompSegments
			.filter((s) => s.segClass === cls)
			.map((s) => removeTrailingNewline(readFileSync(join(nixHomeDir, s.relPath), "utf8")));
		return `${bodies.join("\n\n")}\n`;
	};

	writeFileEnsureDir(join(ompDir, "AGENTS.md"), compose("context"));
	writeFileEnsureDir(join(ompDir, "PERSONALITY.md"), compose("personality"));
	writeFileEnsureDir(join(ompDir, "RULES.md"), compose("persistent"));

	mkdirSync(join(ompDir, "rules"), { recursive: true });
	const ompRules = ompSegments.filter((s) => s.segClass === "onDemand" || s.segClass === "critical");
	for (const seg of ompRules) {
		const body = removeTrailingNewline(readFileSync(join(nixHomeDir, seg.relPath), "utf8"));
		const alwaysApplyLine = seg.segClass === "critical" ? "alwaysApply: true\n" : "";
		const rendered = `---\ndescription: ${JSON.stringify(seg.description ?? "")}\n${alwaysApplyLine}---\n\n${body}\n`;
		writeFileEnsureDir(join(ompDir, "rules", `${seg.name}.md`), rendered);
	}

	const ruleNames = ompRules.map((s) => `${s.name}.md`).sort(asciiCompare);
	writeFileEnsureDir(ompRulesPath, ruleNames.map((n) => `${n}\n`).join(""));
}

function createMinimalNixHome(
	nixHomeDir: string,
	options?: {
		manifestBody?: string;
		extraFiles?: Record<string, string>;
		skipSegments?: boolean;
	},
): void {
	writeFileEnsureDir(join(nixHomeDir, "files/omp-background-mode.ts"), "// ext\nexport default function () {}\n");
	writeFileEnsureDir(join(nixHomeDir, "files/omp-agent-config.yml"), "setupVersion: 3\n");
	writeFileEnsureDir(join(nixHomeDir, "files/agent-instructions/agents/browser.md"), "# Browser\n");

	if (!options?.skipSegments) {
		writeFileEnsureDir(join(nixHomeDir, "files/agent-instructions/segments/ctx.md"), "# Context\n");
		writeFileEnsureDir(join(nixHomeDir, "files/agent-instructions/segments/pers.md"), "# Persistent\n");
		writeFileEnsureDir(join(nixHomeDir, "files/agent-instructions/segments/ond.md"), "# OnDemand\n");
		writeFileEnsureDir(join(nixHomeDir, "files/agent-instructions/segments/crit.md"), "# Critical\n");
		writeFileEnsureDir(join(nixHomeDir, "files/agent-instructions/segments/sty.md"), "# Style\n");
		writeFileEnsureDir(join(nixHomeDir, "files/agent-instructions/segments/agy.md"), "# AgyOnly\n");
	}

	const defaultBody = `let
  allHarnesses = [ "omp" "claude" "codex" "agy" ];
  segment = source: class: harnesses: order: {
    inherit class harnesses order source;
  };
in
{
  ctx = segment ./files/agent-instructions/segments/ctx.md "context" allHarnesses 100;
  agy-only = segment ./files/agent-instructions/segments/agy.md "context" [ "agy" ] 900;
  pers = segment ./files/agent-instructions/segments/pers.md "persistent" allHarnesses 100;
  ond = (segment ./files/agent-instructions/segments/ond.md "onDemand" allHarnesses 100) // { description = "On-demand rule."; };
  crit = (segment ./files/agent-instructions/segments/crit.md "critical" allHarnesses 100) // { description = "Critical rule."; };
  sty = segment ./files/agent-instructions/segments/sty.md "personality" [ "omp" "agy" ] 100;
}
`;
	writeFileEnsureDir(join(nixHomeDir, "agent-instruction-segments.nix"), options?.manifestBody ?? defaultBody);

	for (const [rel, text] of Object.entries(options?.extraFiles ?? {})) {
		writeFileEnsureDir(join(nixHomeDir, rel), text);
	}
}

function withCaseDir(
	fn: (dirs: {
		root: string;
		nixHomeDir: string;
		ompDir: string;
		ompRulesPath: string;
		ompAgentsPath: string;
	}) => void,
): void {
	const scratchBase = process.env.OMP_BG_TEST_SCRATCH || tmpdir();
	mkdirSync(scratchBase, { recursive: true });
	const root = mkdtempSync(join(scratchBase, "omp-bg-case-"));
	try {
		fn({
			root,
			nixHomeDir: join(root, "nix-home"),
			ompDir: join(root, "omp-agent"),
			ompRulesPath: join(root, "state/omp-rules"),
			ompAgentsPath: join(root, "state/omp-agents"),
		});
	} finally {
		rmSync(root, { recursive: true, force: true });
	}
}

test("background delegation guides only the parent and restores task settings", async () => {
	const settings = new Map<string, unknown>();
	const handlers = new Map();
	const schema = () => zod;
	const zod = { string: schema, object: schema, optional: schema, describe: schema, array: schema,
		number: schema, boolean: schema, min: schema };
	mod.default({
		pi: { settings }, zod,
		on: (name: string, fn: unknown) => handlers.set(name, fn),
		registerCommand() {},
		registerTool() {},
	} as unknown as Parameters<typeof mod.default>[0]);

	const sol = "openai-codex/gpt-6.2-sol";
	const opus = "anthropic/claude-opus-5-6";
	const neon = "google-ai-ultra/gemini-4-neon";
	let state: { mode: string; roles?: Record<string, string> } = { mode: "off" };
	async function start(model: string, name = "main", systemPrompt: string[] | string = ["base"]) {
		const [provider, id] = model.split("/");
		const ctx = {
			agent: { kind: name === "main" ? "main" : "sub", name },
			model: { provider, id },
			sessionManager: { getBranch: () => [{ type: "custom", customType: "bg-mode", data: state }] },
		};
		return handlers.get("before_agent_start")({ systemPrompt }, ctx);
	}
	async function prompt(model: string, name = "main", systemPrompt: string[] | string = ["base"]) {
		return (await start(model, name, systemPrompt))?.systemPrompt ?? systemPrompt;
	}
	const astra = "openai-codex/gpt-6.3-astra";
	const STYLE = "Answer style for this reply";
	type Msg = { role: string; customType?: string; content: unknown; timestamp: number };
	async function context(messages: Msg[], model = astra, name = "main"): Promise<Msg[] | undefined> {
		const [provider, id] = model.split("/");
		const ctx = {
			agent: { kind: name === "main" ? "main" : "sub", name },
			model: { provider, id },
			sessionManager: { getBranch: () => [{ type: "custom", customType: "bg-mode", data: state }] },
		};
		return (await handlers.get("context")({ type: "context", messages }, ctx))?.messages;
	}
	const roles = (messages: Msg[] | undefined) =>
		messages?.map(m => (typeof m.content === "string" && m.content.startsWith(STYLE) ? "style" : m.customType ?? m.role));
	const answerStyle = async (model: string, name = "main") =>
		(await context([{ role: "user", content: "q", timestamp: 1 }], model, name))?.some(
			m => typeof m.content === "string" && m.content.startsWith(STYLE),
		) ?? false;

	for (const [mode, model] of [
		["on", opus],
		["sol", sol],
		["astra", "openai-codex/gpt-6.3-astra"],
		["neon", neon],
		["sonnet", "anthropic/claude-sonnet-5-6"],
	]) {
		state = { mode };
		const parent = await prompt(model);
		expect(settings.get("modelRoles")).toMatchObject({ task: mode === "sonnet" ? SONNET_TASK : BACKGROUND_TASK });
		if (mode === "neon") {
			expect(settings.get("modelRoles")).toMatchObject({ default: `${neon}:medium` });
		}
		expect(settings.has("task.enableEffort")).toBe(false);
		expect(parent.join(" ")).toContain("which files it owns");
		expect(parent.join(" ")).not.toContain("`lo`");
		const joined = parent.join(" ");
		expect(joined.includes("# Autonomy and persistence")).toBe(mode === "sol" || mode === "astra");
		expect(joined.includes("DBR-06")).toBe(mode === "sol" || mode === "astra");
		// Sol keeps its 6.2 excerpts. Astra gets the 6.3 excerpts plus the analysis and reporting rules.
		expect(joined.includes("# Coding Style")).toBe(mode === "sol");
		expect(joined.includes("# Completing the user's task")).toBe(mode === "astra");
		expect(joined.includes("## Analysis and reporting")).toBe(mode === "astra");
		expect(await prompt(model, "main", parent)).toEqual(parent);
		// The per-reply reading rules reach only the Astra main agent.
		expect(await answerStyle(model)).toBe(mode === "astra");
		expect(await answerStyle(astra, "task")).toBe(false);
		if (mode === "astra") {
			const loop: Msg[] = [
				{ role: "user", content: "q1", timestamp: 1 },
				{ role: "assistant", content: [], timestamp: 2 },
				{ role: "toolResult", content: [], timestamp: 3 },
			];
			// One copy sits right after the prompt for every request of its tool loop.
			expect(roles(await context(loop))).toEqual(["user", "style", "assistant", "toolResult"]);
			// A background-job wake starts a run too; copies from earlier requests never pile up.
			const woken = [
				...(await context(loop))!,
				{ role: "assistant", content: [], timestamp: 4 },
				{ role: "custom", customType: "async-result", content: "done", timestamp: 5 },
			];
			expect(roles(await context(woken))).toEqual([
				"user", "assistant", "toolResult", "assistant", "async-result", "style",
			]);
		}

		expect(await prompt(sol, "task", "base")).toBe("base");
		expect(await prompt(sol, "task")).toEqual(["base"]);
		expect(await prompt(sol, "security-reviewer")).toEqual(["base"]);
		expect(await prompt(opus, "task")).toEqual(["base"]);
	}
	state = { mode: "on", roles: { task: opus } };
	expect(await prompt(opus)).toEqual(["base"]);
	expect(await prompt(sol, "task")).toEqual(["base"]);
	expect(settings.has("task.enableEffort")).toBe(false);
	state = { mode: "on" };
	await prompt(opus);
	state = { mode: "off" };
	expect(await prompt(opus)).toEqual(["base"]);
	expect(await answerStyle(astra)).toBe(false);
	expect(await prompt(sol)).toEqual(["base"]);
	expect(await prompt(sol, "task")).toEqual(["base"]);
	expect(settings.has("task.enableEffort")).toBe(false);
});

function createBgHarness(initialModel = "anthropic/claude-opus-5-6", initialThinking = "high") {
	const settings = new Map<string, unknown>();
	const handlers = new Map<string, (...args: unknown[]) => Promise<unknown> | unknown>();
	const registeredTools: string[] = [];
	const commands = new Map<string, { handler: (args: string, ctx: unknown) => Promise<void> }>();
	const entries: unknown[] = [];
	const statuses: Array<[string, string]> = [];
	let currentModel = initialModel;
	let thinkingLevel = initialThinking;

	const schema = () => zod;
	const zod = {
		string: schema,
		object: schema,
		optional: schema,
		describe: schema,
		array: schema,
		number: schema,
		boolean: schema,
		min: schema,
	};
	const toModelObj = (selector: string) => {
		const [provider, id] = selector.split("/");
		return { provider, id };
	};
	mod.default({
		pi: { settings },
		zod,
		on: (name: string, fn: (...args: unknown[]) => Promise<unknown> | unknown) => handlers.set(name, fn),
		registerCommand: (name: string, def: { handler: (args: string, ctx: unknown) => Promise<void> }) => {
			commands.set(name, def);
		},
		registerTool: (def: { name: string }) => {
			registeredTools.push(def.name);
		},
		getThinkingLevel: () => thinkingLevel,
		setThinkingLevel: (level: string) => {
			thinkingLevel = level;
		},
		setModel: async (model: { provider: string; id: string }) => {
			currentModel = `${model.provider}/${model.id}`;
			return true;
		},
		appendEntry: (customType: string, data: unknown) => {
			entries.push({ type: "custom", customType, data });
		},
	} as unknown as Parameters<typeof mod.default>[0]);

	const makeCtx = (kind: "main" | "sub" = "main", model = currentModel) => ({
		agent: { kind, name: kind === "main" ? "main" : "task" },
		model: toModelObj(model),
		models: {
			current: () => toModelObj(currentModel),
			resolve: (selector: string) => toModelObj(selector),
		},
		sessionManager: { getBranch: () => entries },
		ui: {
			notify: () => {},
			setStatus: (key: string, val: string) => statuses.push([key, val]),
		},
	});

	return {
		settings,
		handlers,
		registeredTools,
		entries,
		statuses,
		get currentModel() {
			return currentModel;
		},
		setCurrentModel(selector: string) {
			currentModel = selector;
		},
		get thinkingLevel() {
			return thinkingLevel;
		},
		runBg: (args: string) => commands.get("bg")!.handler(args, makeCtx("main")),
		callTool: (toolName: string, input: Record<string, unknown>, kind: "main" | "sub" = "main", model?: string) =>
			handlers.get("tool_call")!({ toolName, input }, makeCtx(kind, model ?? currentModel)),
		sync: () => handlers.get("session_start")!({}, makeCtx("main")),
	};
}

test("switching Sol → Astra → Sonnet replaces profile roles and restores the original model on exit", async () => {
	const h = createBgHarness();
	for (const mode of ["sol", "astra"]) {
		await h.runBg(mode);
		const agents = h.settings.get("task.agentModelOverrides");
		if (mode === "sol") expect(agents).toHaveProperty("security-reviewer", "openai-codex/gpt-6.3-astra:max");
		else expect(agents).not.toHaveProperty("security-reviewer");
		expect(h.settings.get("modelRoles")).toMatchObject({
			plan: "openai-codex/gpt-6.3-astra:high",
			slow: "openai-codex/gpt-6.3-astra:max",
			advisor: "anthropic/claude-sonnet-5-6:medium",
		});
	}
	await h.runBg("sonnet");
	await h.sync();
	expect(h.currentModel).toBe("anthropic/claude-sonnet-5-6");
	expect(h.thinkingLevel).toBe("medium");
	expect(h.settings.get("modelRoles")).toEqual({
		default: "anthropic/claude-sonnet-5-6:medium",
		plan: "anthropic/claude-sonnet-5-6:high",
		task: SONNET_TASK,
	});
	expect(h.settings.get("task.agentModelOverrides")).toEqual({
		reviewer: "openai-codex/gpt-6.3-astra:medium, google-ai-ultra/gemini-4-neon:medium, google/gemini-4-neon:medium",
	});
	await h.runBg("off");
	expect(h.currentModel).toBe("anthropic/claude-opus-5-6");
	expect(h.thinkingLevel).toBe("high");
	expect(h.settings.has("modelRoles")).toBe(false);
	expect(h.settings.has("task.agentModelOverrides")).toBe(false);
});

test("/bg neon excludes Neon from review and skips GPT-only main guards while normalizing Sol subagents", async () => {
	const h = createBgHarness();
	try {
		await h.runBg("on");
		expect(h.settings.get("task.agentModelOverrides")).toEqual({
			reviewer: "google-ai-ultra/gemini-4-neon:medium, google/gemini-4-neon:medium, anthropic/claude-sonnet-5-6:high",
		});

		await h.runBg("neon");
		expect(h.currentModel).toBe("google-ai-ultra/gemini-4-neon");
		expect(h.thinkingLevel).toBe("medium");
		expect(h.settings.get("modelRoles")).toEqual({
			default: "google-ai-ultra/gemini-4-neon:medium",
			plan: "google-ai-ultra/gemini-4-neon:high",
			task: BACKGROUND_TASK,
		});
		expect(h.settings.get("task.agentModelOverrides")).toEqual({
			reviewer: "openai-codex/gpt-6.3-astra:medium, anthropic/claude-sonnet-5-6:high",
		});
		expect(h.registeredTools.filter((n) => n === "ask")).toEqual([]);

		// Main ask without brief and main bash with dummy ready are NOT altered under /bg neon.
		expect(await h.callTool("ask", { questions: [{ id: "q", question: "Proceed?", options: [] }] })).toBeUndefined();
		expect(
			await h.callTool("bash", { command: "echo hi", name: "job", timeout: 0, ready: {} }),
		).toBeUndefined();

		// Subagent Sol bash/task calls are still normalized under /bg neon.
		const subRes = (await h.callTool(
			"bash",
			{ command: "echo hi", name: "job", timeout: 0, ready: {} },
			"sub",
			"openai-codex/gpt-6.2-sol",
		)) as { input?: Record<string, unknown> } | undefined;
		expect(subRes?.input).toEqual({ command: "echo hi", timeout: 300 });
	} finally {
		await h.runBg("off");
	}
});

test("GPT bg profiles keep custom ask brief guard and main strict-schema normalization", async () => {
	const h = createBgHarness();
	try {
		await h.runBg("sol");
		expect(h.registeredTools.filter((n) => n === "ask")).toEqual(["ask"]);
		const askBlocked = (await h.callTool("ask", {
			questions: [{ id: "q", question: "Proceed?", options: [] }],
		})) as { block?: boolean } | undefined;
		expect(askBlocked?.block).toBe(true);

		const bashNorm = (await h.callTool("bash", {
			command: "echo hi",
			name: "job",
			timeout: 0,
			ready: {},
		})) as { input?: Record<string, unknown> } | undefined;
		expect(bashNorm?.input).toEqual({ command: "echo hi", timeout: 300 });
	} finally {
		await h.runBg("off");
	}
});

test("model_change neither auto-enters nor auto-exits bg mode and /bg off restores prevModel", async () => {
	const h = createBgHarness("anthropic/claude-opus-5-6", "high");
	try {
		// Switching via Alt+P (model_change) to Sol, Astra, or Neon does not activate /bg.
		for (const selector of [
			"openai-codex/gpt-6.2-sol",
			"openai-codex/gpt-6.3-astra",
			"google-ai-ultra/gemini-4-neon",
		]) {
			h.entries.push({ type: "model_change", model: selector, resolvedModelIsFallback: false });
			h.setCurrentModel(selector);
			await h.sync();
			expect(h.settings.has("modelRoles")).toBe(false);
		}

		// Activate /bg on while on Neon: prevModel is Neon/high, /bg switches main to Opus.
		await h.runBg("on");
		expect(h.currentModel).toBe("anthropic/claude-opus-5-6");

		// Manual Alt+P change to Neon during /bg on keeps /bg active (does not auto-exit) and marks badge (↻/bg).
		h.entries.push({
			type: "model_change",
			model: "google-ai-ultra/gemini-4-neon",
			role: "temporary",
			resolvedModelIsFallback: false,
		});
		h.setCurrentModel("google-ai-ultra/gemini-4-neon");
		await h.sync();
		expect(h.settings.get("modelRoles")).toMatchObject({ task: BACKGROUND_TASK });
		expect(h.statuses.at(-1)?.[1]).toContain("bg:Opus(↻/bg)");

		// /bg off restores the pre-/bg model and thinking level recorded in the bg-mode entry.
		await h.runBg("off");
		expect(h.currentModel).toBe("google-ai-ultra/gemini-4-neon");
		expect(h.thinkingLevel).toBe("high");
		expect(h.settings.has("modelRoles")).toBe(false);
	} finally {
		await h.runBg("off");
	}
});

describe("omp-background-mode statusline switch check", () => {
	test("QA-7: named exports preserve default ExtensionAPI function", () => {
		expect(typeof mod.default).toBe("function");
		expect(typeof parseManifestSegments).toBe("function");
		expect(typeof checkRepoUnswitched).toBe("function");
		expect(typeof defaultOmpRulesPath).toBe("function");
		expect(typeof defaultOmpAgentsPath).toBe("function");
	});

	test("QA-1: real /etc/nix-darwin/home with agy-tools matches freshly deployed OMP dir", () => {
		withCaseDir(({ ompDir, ompRulesPath, ompAgentsPath }) => {
			deployOmpFromHome(REAL_NIX_HOME, ompDir, ompRulesPath, ompAgentsPath);
			expect(checkRepoUnswitched(ompDir, REAL_NIX_HOME, ompRulesPath, ompAgentsPath)).toBe(false);
		});
	});

	test("QA-1b: live ~/.omp/agent matches real manifest once background-mode.ts itself matches", () => {
		if (!existsSync(join(LIVE_OMP_DIR, "AGENTS.md"))) return;
		withCaseDir(({ ompDir, ompRulesPath, ompAgentsPath }) => {
			for (const rel of ["AGENTS.md", "PERSONALITY.md", "RULES.md", "config.yml"]) {
				writeFileEnsureDir(join(ompDir, rel), readFileSync(join(LIVE_OMP_DIR, rel), "utf8"));
			}
			cpSync(join(LIVE_OMP_DIR, "agents"), join(ompDir, "agents"), { recursive: true });
			cpSync(join(LIVE_OMP_DIR, "rules"), join(ompDir, "rules"), { recursive: true });
			writeFileEnsureDir(
				join(ompDir, "extensions/background-mode.ts"),
				readFileSync(join(REAL_NIX_HOME, "files/omp-background-mode.ts"), "utf8"),
			);
			if (existsSync(LIVE_OMP_RULES)) {
				writeFileEnsureDir(ompRulesPath, readFileSync(LIVE_OMP_RULES, "utf8"));
			}
			if (existsSync(LIVE_OMP_AGENTS)) {
				writeFileEnsureDir(ompAgentsPath, readFileSync(LIVE_OMP_AGENTS, "utf8"));
			}
			expect(checkRepoUnswitched(ompDir, REAL_NIX_HOME, ompRulesPath, ompAgentsPath)).toBe(false);
		});
	});

	test("QA-2a: adding non-OMP context/persistent/critical/personality segments does not trigger switch", () => {
		withCaseDir(({ nixHomeDir, ompDir, ompRulesPath, ompAgentsPath }) => {
			createMinimalNixHome(nixHomeDir);
			deployOmpFromHome(nixHomeDir, ompDir, ompRulesPath, ompAgentsPath);
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(false);

			writeFileEnsureDir(join(nixHomeDir, "files/agent-instructions/segments/extra-ctx.md"), "# Extra\n");
			writeFileEnsureDir(join(nixHomeDir, "files/agent-instructions/segments/extra-pers.md"), "# ExtraPers\n");
			writeFileEnsureDir(join(nixHomeDir, "files/agent-instructions/segments/extra-crit.md"), "# ExtraCrit\n");
			writeFileEnsureDir(join(nixHomeDir, "files/agent-instructions/segments/extra-sty.md"), "# ExtraSty\n");
			const updated = `let
  allHarnesses = [ "omp" "claude" "codex" "agy" ];
  segment = source: class: harnesses: order: {
    inherit class harnesses order source;
  };
in
{
  ctx = segment ./files/agent-instructions/segments/ctx.md "context" allHarnesses 100;
  agy-only = segment ./files/agent-instructions/segments/agy.md "context" [ "agy" ] 900;
  extra-ctx = segment ./files/agent-instructions/segments/extra-ctx.md "context" [ "agy" "claude" ] 950;
  pers = segment ./files/agent-instructions/segments/pers.md "persistent" allHarnesses 100;
  extra-pers = segment ./files/agent-instructions/segments/extra-pers.md "persistent" [ "codex" ] 200;
  ond = (segment ./files/agent-instructions/segments/ond.md "onDemand" allHarnesses 100) // { description = "On-demand rule."; };
  crit = (segment ./files/agent-instructions/segments/crit.md "critical" allHarnesses 100) // { description = "Critical rule."; };
  extra-crit = segment ./files/agent-instructions/segments/extra-crit.md "critical" [ "claude" "agy" ] 200 // { description = "Claude/agy critical."; };
  sty = segment ./files/agent-instructions/segments/sty.md "personality" [ "omp" "agy" ] 100;
  extra-sty = segment ./files/agent-instructions/segments/extra-sty.md "personality" [ "agy" ] 200;
}
`;
			writeFileEnsureDir(join(nixHomeDir, "agent-instruction-segments.nix"), updated);
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(false);
		});
	});

	test("QA-2b: non-OMP onDemand segment mutates config.yml ignoredSkills and triggers switch until synced", () => {
		withCaseDir(({ nixHomeDir, ompDir, ompRulesPath, ompAgentsPath }) => {
			createMinimalNixHome(nixHomeDir);
			deployOmpFromHome(nixHomeDir, ompDir, ompRulesPath, ompAgentsPath);

			writeFileEnsureDir(join(nixHomeDir, "files/agent-instructions/segments/codex-ond.md"), "# Codex\n");
			const withCodexOnDemand = readFileSync(join(nixHomeDir, "agent-instruction-segments.nix"), "utf8").replace(
				"}\n",
				'  codex-ond = segment ./files/agent-instructions/segments/codex-ond.md "onDemand" [ "codex" ] 200 // { description = "Codex only onDemand."; };\n}\n',
			);
			writeFileEnsureDir(join(nixHomeDir, "agent-instruction-segments.nix"), withCodexOnDemand);
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(true);

			// Deploy again so config.yml ignoredSkills includes codex-ond; verify false.
			deployOmpFromHome(nixHomeDir, ompDir, ompRulesPath, ompAgentsPath);
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(false);

			// Remove the trailing onDemand segment while leaving stale config.yml; hindsight anchor must catch it.
			const withoutCodexOnDemand = withCodexOnDemand.replace(
				'  codex-ond = segment ./files/agent-instructions/segments/codex-ond.md "onDemand" [ "codex" ] 200 // { description = "Codex only onDemand."; };\n',
				"",
			);
			writeFileEnsureDir(join(nixHomeDir, "agent-instruction-segments.nix"), withoutCodexOnDemand);
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(true);
		});
	});

	test("QA-3: modifying any OMP segment body triggers switch", () => {
		const filesToMutate = [
			"files/agent-instructions/segments/ctx.md",
			"files/agent-instructions/segments/pers.md",
			"files/agent-instructions/segments/ond.md",
			"files/agent-instructions/segments/crit.md",
			"files/agent-instructions/segments/sty.md",
		];
		for (const rel of filesToMutate) {
			withCaseDir(({ nixHomeDir, ompDir, ompRulesPath, ompAgentsPath }) => {
				createMinimalNixHome(nixHomeDir);
				deployOmpFromHome(nixHomeDir, ompDir, ompRulesPath, ompAgentsPath);
				const prev = readFileSync(join(nixHomeDir, rel), "utf8");
				writeFileEnsureDir(join(nixHomeDir, rel), `${prev}\nextra\n`);
				expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(true);
			});
		}
	});

	test("QA-4a: adding/removing/reordering OMP segments and editing class or description triggers switch", () => {
		withCaseDir(({ nixHomeDir, ompDir, ompRulesPath, ompAgentsPath }) => {
			createMinimalNixHome(nixHomeDir);
			writeFileEnsureDir(join(nixHomeDir, "files/agent-instructions/segments/ctx2.md"), "# Ctx2\n");
			const baseManifest = `let
  allHarnesses = [ "omp" "claude" "codex" "agy" ];
  segment = source: class: harnesses: order: {
    inherit class harnesses order source;
  };
in
{
  ctx = segment ./files/agent-instructions/segments/ctx.md "context" allHarnesses 100;
  ctx2 = segment ./files/agent-instructions/segments/ctx2.md "context" allHarnesses 200;
  pers = segment ./files/agent-instructions/segments/pers.md "persistent" allHarnesses 100;
  ond = segment ./files/agent-instructions/segments/ond.md "onDemand" allHarnesses 100 // { description = "On-demand rule."; };
  crit = segment ./files/agent-instructions/segments/crit.md "critical" allHarnesses 100 // { description = "Critical rule."; };
  sty = segment ./files/agent-instructions/segments/sty.md "personality" [ "omp" "agy" ] 100;
}
`;
			writeFileEnsureDir(join(nixHomeDir, "agent-instruction-segments.nix"), baseManifest);
			deployOmpFromHome(nixHomeDir, ompDir, ompRulesPath, ompAgentsPath);
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(false);

			// Reorder ctx2 before ctx.
			writeFileEnsureDir(
				join(nixHomeDir, "agent-instruction-segments.nix"),
				baseManifest.replace("200;", "100;").replace("100;", "200;"),
			);
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(true);

			// Switch ond -> critical.
			writeFileEnsureDir(
				join(nixHomeDir, "agent-instruction-segments.nix"),
				baseManifest.replace('"onDemand"', '"critical"'),
			);
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(true);

			// Edit description.
			writeFileEnsureDir(
				join(nixHomeDir, "agent-instruction-segments.nix"),
				baseManifest.replace("On-demand rule.", "Changed description."),
			);
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(true);

			// Remove ond rule while deployed rule still exists in omp-rules.
			writeFileEnsureDir(
				join(nixHomeDir, "agent-instruction-segments.nix"),
				baseManifest.replace(
					'  ond = segment ./files/agent-instructions/segments/ond.md "onDemand" allHarnesses 100 // { description = "On-demand rule."; };\n',
					"",
				),
			);
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(true);
		});
	});

	test("QA-4b: omp-rules ASCII .md sort boundary, empty class newline, and zero OMP rules", () => {
		withCaseDir(({ nixHomeDir, ompDir, ompRulesPath, ompAgentsPath }) => {
			createMinimalNixHome(nixHomeDir, {
				skipSegments: true,
				extraFiles: {
					"files/agent-instructions/segments/foo.md": "# Foo\n",
					"files/agent-instructions/segments/foo-approval.md": "# Foo Approval\n",
				},
				manifestBody: `let
  segment = source: class: harnesses: order: {
    inherit class harnesses order source;
  };
in
{
  foo = segment ./files/agent-instructions/segments/foo.md "onDemand" [ "omp" ] 100 // { description = "Foo"; };
  foo-approval = segment ./files/agent-instructions/segments/foo-approval.md "critical" [ "omp" ] 200 // { description = "Foo approval"; };
}
`,
			});
			deployOmpFromHome(nixHomeDir, ompDir, ompRulesPath, ompAgentsPath);
			expect(readFileSync(ompRulesPath, "utf8")).toBe("foo-approval.md\nfoo.md\n");
			expect(readFileSync(join(ompDir, "AGENTS.md"), "utf8")).toBe("\n");
			expect(readFileSync(join(ompDir, "PERSONALITY.md"), "utf8")).toBe("\n");
			expect(readFileSync(join(ompDir, "RULES.md"), "utf8")).toBe("\n");
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(false);

			// Empty AGENTS.md ("") instead of "\n" must trigger switch.
			writeFileEnsureDir(join(ompDir, "AGENTS.md"), "");
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(true);

			// Zero OMP rules with empty omp-rules passes.
			createMinimalNixHome(nixHomeDir, {
				skipSegments: true,
				manifestBody: `let
  segment = source: class: harnesses: order: {
    inherit class harnesses order source;
  };
in
{
}
`,
			});
			deployOmpFromHome(nixHomeDir, ompDir, ompRulesPath, ompAgentsPath);
			expect(readFileSync(ompRulesPath, "utf8")).toBe("");
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(false);
		});
	});

	test("QA-5a: parser handles valid Nix forms, comments, escapes, and literal strings", () => {
		withCaseDir(({ nixHomeDir, ompDir, ompRulesPath, ompAgentsPath }) => {
			const manifest = `# Leading comment
let
  interactive = [ "omp" "agy" ];
  segment = source: class: harnesses: order: {
    inherit order source class harnesses; /* block comment */
  };
in
{
  /* block comment before entry */
  ctx-main = segment ./files/agent-instructions/segments/ctx.md "context" [ "omp" ] 100 // { description = "Optional on ctx"; };
  pers = (segment ./files/agent-instructions/segments/pers.md "persistent" [ "omp" ] 100);
  ond = (
    segment ./files/agent-instructions/segments/ond.md "onDemand" interactive 100
    // { description = "Handles segment ./files/fake.md # not comment \\"quote\\" and \\$VAR"; }
  );
  "2fa" = (segment ./files/agent-instructions/segments/crit.md "critical" [ "omp" ] 100) // { description = "Literal \\t\\r \\$foo"; };
  sty = segment ./files/agent-instructions/segments/sty.md "personality" interactive 100;
}
`;
			createMinimalNixHome(nixHomeDir, { manifestBody: manifest });
			const parsed = parseManifestSegments(manifest);
			expect(parsed).toBeDefined();
			expect(parsed?.find((s) => s.name === "ond")?.description).toBe(
				'Handles segment ./files/fake.md # not comment "quote" and $VAR',
			);
			expect(parsed?.find((s) => s.name === "2fa")?.description).toBe("Literal \t\r $foo");
			deployOmpFromHome(nixHomeDir, ompDir, ompRulesPath, ompAgentsPath);
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(false);
		});
	});

	test("QA-5b: parser fails closed on invalid/unsupported Nix and returns false when nixHomeDir missing", () => {
		const validLet = `let
  allHarnesses = [ "omp" "agy" ];
  segment = source: class: harnesses: order: { inherit class harnesses order source; };
in
`;
		const invalidManifests = [
			// Interpolation in description
			`${validLet}{ x = segment ./files/a.md "onDemand" allHarnesses 100 // { description = "hi \${x}"; }; }`,
			// Multiline '' string
			`${validLet}{ x = segment ./files/a.md "onDemand" allHarnesses 100 // { description = ''hi''; }; }`,
			// Unterminated block comment
			`${validLet}/* unterminated { }`,
			// Unknown harness binding
			`${validLet}{ x = segment ./files/a.md "context" unknownList 100; }`,
			// Missing segment constructor in let
			`let allHarnesses = [ "omp" ]; in { x = segment ./files/a.md "context" allHarnesses 100; }`,
			// Disallowed let binding
			`${validLet}extra = 123;`,
			// Non-segment entry
			`${validLet}{ x = { source = ./files/a.md; }; }`,
			// Trailing tokens after attrset
			`${validLet}{ x = segment ./files/a.md "context" allHarnesses 100; } // { }`,
			// Out-of-range order
			`${validLet}{ x = segment ./files/a.md "context" allHarnesses 99; }`,
			`${validLet}{ x = segment ./files/a.md "context" allHarnesses 1000; }`,
			// Duplicate path even via ./ normalization
			`${validLet}{ a = segment ./files/a.md "context" allHarnesses 100; b = segment ./files/./a.md "context" allHarnesses 200; }`,
			// Path escaping home/files via ..
			`${validLet}{ a = segment ./files/../secret.md "context" allHarnesses 100; }`,
			// Empty or multiline description
			`${validLet}{ a = segment ./files/a.md "onDemand" allHarnesses 100 // { description = ""; }; }`,
			`${validLet}{ a = segment ./files/a.md "onDemand" allHarnesses 100 // { description = "a\\nb"; }; }`,
			// Missing description on rule class
			`${validLet}{ a = segment ./files/a.md "critical" allHarnesses 100; }`,
			// Codex on personality
			`${validLet}{ a = segment ./files/a.md "personality" [ "codex" ] 100; }`,
			// Duplicate // { description = ...; }
			`${validLet}{ a = (segment ./files/a.md "onDemand" allHarnesses 100 // { description = "a"; }) // { description = "b"; }; }`,
		];

		for (const bad of invalidManifests) {
			expect(parseManifestSegments(bad)).toBeUndefined();
		}

		withCaseDir(({ root, nixHomeDir, ompDir, ompRulesPath, ompAgentsPath }) => {
			createMinimalNixHome(nixHomeDir);
			deployOmpFromHome(nixHomeDir, ompDir, ompRulesPath, ompAgentsPath);

			// Invalid manifest triggers fail-closed true.
			writeFileEnsureDir(join(nixHomeDir, "agent-instruction-segments.nix"), invalidManifests[0]);
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(true);

			// Deleted manifest in existing nixHomeDir triggers true.
			rmSync(join(nixHomeDir, "agent-instruction-segments.nix"));
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(true);

			// Non-existent nixHomeDir returns false.
			expect(checkRepoUnswitched(ompDir, join(root, "does-not-exist"), ompRulesPath, ompAgentsPath)).toBe(false);
		});
	});

	test("QA-6a: non-segment mismatches, missing deployed files, unmanaged rules/agents, and missing registry fallback", () => {
		withCaseDir(({ nixHomeDir, ompDir, ompRulesPath, ompAgentsPath }) => {
			createMinimalNixHome(nixHomeDir);
			deployOmpFromHome(nixHomeDir, ompDir, ompRulesPath, ompAgentsPath);

			// Unmanaged user rule in ompDir/rules/ is ignored when omp-rules matches.
			writeFileEnsureDir(join(ompDir, "rules/user-custom.md"), "---\ndescription: mine\n---\n\nhi\n");
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(false);

			// Removing omp-rules falls back to rules/ directory comparison, catching user-custom.md mismatch.
			rmSync(ompRulesPath);
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(true);
			rmSync(join(ompDir, "rules/user-custom.md"));
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(false);

			// Unmanaged user agent in ompDir/agents/ is ignored when omp-agents matches, caught if omp-agents missing.
			deployOmpFromHome(nixHomeDir, ompDir, ompRulesPath, ompAgentsPath);
			writeFileEnsureDir(join(ompDir, "agents/user-agent.md"), "---\nname: user-agent\n---\n\nhi\n");
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(false);
			rmSync(ompAgentsPath);
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(true);
			rmSync(join(ompDir, "agents/user-agent.md"));
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(false);

			// Adding a new agent in repo triggers switch until deployed, and removing it triggers switch.
			deployOmpFromHome(nixHomeDir, ompDir, ompRulesPath, ompAgentsPath);
			writeFileEnsureDir(join(nixHomeDir, "files/agent-instructions/agents/verifier.md"), "# Verifier\n");
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(true);
			deployOmpFromHome(nixHomeDir, ompDir, ompRulesPath, ompAgentsPath);
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(false);
			rmSync(join(nixHomeDir, "files/agent-instructions/agents/verifier.md"));
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(true);

			// Re-deploy and test individual artifact mismatches.
			deployOmpFromHome(nixHomeDir, ompDir, ompRulesPath, ompAgentsPath);
			for (const rel of [
				"extensions/background-mode.ts",
				"agents/browser.md",
				"config.yml",
				"AGENTS.md",
				"rules/ond.md",
			]) {
				const target = join(ompDir, rel);
				const saved = readFileSync(target, "utf8");
				rmSync(target);
				expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(true);
				writeFileEnsureDir(target, `# drift\n${saved}`);
				expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(true);
				writeFileEnsureDir(target, saved);
			}
			expect(checkRepoUnswitched(ompDir, nixHomeDir, ompRulesPath, ompAgentsPath)).toBe(false);
		});
	});

	test("QA-6b: defaultOmpRulesPath and defaultOmpAgentsPath reject empty or relative XDG_STATE_HOME", () => {
		const prev = process.env.XDG_STATE_HOME;
		try {
			const fallbackRules = join(homedir(), ".local/state/nix-managed-agent/omp-rules");
			const fallbackAgents = join(homedir(), ".local/state/nix-managed-agent/omp-agents");
			process.env.XDG_STATE_HOME = "";
			expect(defaultOmpRulesPath()).toBe(fallbackRules);
			expect(defaultOmpAgentsPath()).toBe(fallbackAgents);
			process.env.XDG_STATE_HOME = "relative/state";
			expect(defaultOmpRulesPath()).toBe(fallbackRules);
			expect(defaultOmpAgentsPath()).toBe(fallbackAgents);
			process.env.XDG_STATE_HOME = "/tmp/custom-xdg-state";
			expect(defaultOmpRulesPath()).toBe("/tmp/custom-xdg-state/nix-managed-agent/omp-rules");
			expect(defaultOmpAgentsPath()).toBe("/tmp/custom-xdg-state/nix-managed-agent/omp-agents");
		} finally {
			if (prev === undefined) delete process.env.XDG_STATE_HOME;
			else process.env.XDG_STATE_HOME = prev;
		}
	});
});
