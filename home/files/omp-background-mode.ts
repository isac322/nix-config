// `/bg` switches the current session to a background profile for work that can run
// slowly as long as quality holds. Each profile names a main model and re-curates only
// the roles and agents whose model differs from the base config; everything else
// inherits it. Overrides live in the runtime settings layer (never mutating config.yml
// on disk) and are re-applied automatically from the session transcript on resume until `/bg off`.
//
// - `on` (default): Claude Opus 5.6 main agent with GPT-6.2 Sol task subagents, keeping
//   orchestration on Opus while offloading implementation and review work from Anthropic quota.
// - `sol` and `astra`: Sol implementation, Astra planning and Sonnet advice.
// - `neon`: Neon planning, Sol implementation and Astra review.
// - `sonnet`: Sonnet planning and implementation with Sol as the backup implementer.
import { createHash } from "node:crypto";
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { isAbsolute, join, posix } from "node:path";
import type { ExtensionAPI } from "@oh-my-pi/pi-coding-agent";
import { lookup } from "@oh-my-pi/pi-coding-agent/config/registry";
import { type JSXNode, jsx } from "@oh-my-pi/pi-tui";

type Profile = {
	label: string;
	mainModel: string;
	mainThinking: string;
	roles: Record<string, string>;
	agents: Record<string, string>;
};

const OPUS = "anthropic/claude-opus-5-6";
const SONNET = "anthropic/claude-sonnet-5-6";
const SOL = "openai-codex/gpt-6.2-sol";
const SOL_TASK = `${SOL}:medium, ${SONNET}:high`;
const SONNET_TASK = `${SONNET}:high, ${SOL}:medium`;
const TASK_DELEGATION =
	"When delegating implementation to `task`, leave only implementation details open and tell each worker which files it owns (a lone worker owns the whole change).";
const ASTRA = "openai-codex/gpt-6.3-astra";
const NEON = "google-ai-ultra/gemini-4-neon";
const NEON_API = "google/gemini-4-neon";
const PROC_STREAMS_PATH_RE = /^proc:\/\/[^/]+\/streams(?:\/.*)?$/;
// Native `wait` idle-window footers (`elapsedReport` in OMP's `tools/wait.ts`) that only ask the
// agent to wait again or end its turn. A footer naming an agent blocked on the caller is not a
// poll: looping on it would park both sides.
const WAIT_POLL_TIMEOUT_RE =
	/(?:^|\n\n)(?:No job finished|No reply|No message from `[^`\n]+`|No service finished) within [^\n]+?\. Nothing else left\? (?:Call `wait` again right away: it then blocks up to [^\n]+?\.|End your turn: results and messages start your next one\.)(?: Read proc:\/\/ for status\.)?$/;
const BUILTIN_OMP_TOOLS: Record<string, true> = {
	read: true,
	bash: true,
	edit: true,
	write: true,
	grep: true,
	glob: true,
	find: true,
	task: true,
	wait: true,
	todo: true,
	ask: true,
	eval: true,
	web_search: true,
	goal: true,
};

// Paragraphs and bullets for GPT `/bg` profiles, copied from the sources below and kept only
// where neither OMP's built-in system prompt nor our shared instructions already say the same
// thing or the opposite. Each model generation gets the excerpts of its own Codex template.
// - `openai/codex` (`219674a394f68f29af6b2a10225c5bd176c9b74c`) `codex-rs/models-manager/models.json` (`slug: "gpt-6.2-sol"`, identical for `gpt-6.2-astra`; `instructions_template`): the last `# Autonomy and persistence` paragraph, `## Writing style` without the unsolicited-recommendations clause, the first and last `## Final answer` paragraphs, the second through fourth `# Rules for getting work done` paragraphs, `# Coding Style` without `(c)`, and the last `# Other instructions:` bullet
// - the same commit (`slug: "gpt-6.3-astra"`, `model_messages.instructions_template`): `## Writing style`, `## Final answer`, `## Writing for others`, `# Rules for getting work done` without the shell-naming paragraph, `# Completing the user's task`, and `# Autonomy and persistence` without the paragraph that waives approval for exceptions in Markdown and skill files. `## Intermediate commentary` and `# When to ask for permission` stay out because they conflict with OMP's progress model and our approval guards.
// - the former `isac-decision-brief` skill (DBR-06, DBR-07, DBR-09, now kept only here for GPT `/bg`)
// - `## Analysis and reporting`: our own rules for GPT-6.3 Astra, which tended to stop analyses with unverified items and to answer at too low a level
// - `ASTRA_ANSWER_STYLE`: our own per-reply reading rules for GPT-6.3 Astra, inserted into each model request after the message that started the run
const GPT_ASK_RULES = [
	"## 사용자 결정이 필요할 때의 `ask` 규칙",
	"",
	"- **가짜 범위 선택지(\"전체 수정 vs 불완전 부분 수정\") 생성 금지 (DBR-09)**: 한 선택지는 \"문제를 제대로 고침\"이고 다른 선택지는 \"일부 파일만 고쳐 버그나 우회 경로를 남겨둠\"인 허수아비 선택지를 만들지 않는다. 이미 승인된 수정 범위라면 `ask` 없이 완전한 수정을 바로 수행하고, 최초 애플리케이션 코드 수정 승인이 필요한 경우라면 `\"제안된 수정 적용 (권장)\"`과 `\"수정 보류 (현재 상태 유지)\"` 또는 실제로 양립 가능한 설계·정책 대안만 제시한다.",
	"- **DBR-06 (`ask` 호출 시 `brief` 필수 포함 및 `todo` 턴 분리 금지)**: 사용자는 에이전트가 내부에서 읽은 파일·도구 출력·서브에이전트 로그·`thinking` 블록을 보지 못하며, `ask` 하단 팝업창의 `question`은 최대 4줄만 표시된다. 결정에 필요한 설명 전체는 `ask`의 `brief` 인자에 사용자와 같은 언어(한국어 대화에서는 평이한 한국어)로 `brief` 인자 설명의 양식대로 쓰고, `questions[].question`에는 1~2줄 핵심 질문만 넣는다. `ask` 직전에 `todo(op=\"done\")` 전용 턴을 따로 돌지 않는다(필요하면 `todo`는 `ask`와 같은 턴에서 최대 1회만 병렬 호출).",
	"- **DBR-07 (내부 코드·설정 키·단계 약어 단독 노출 금지)**: 어시스턴트 본문과 `ask.questions`의 `question`, `options[].label`, `options[].description`, `options[].preview`에 사용자가 먼저 쓰지 않은 내부 변수·설정 키·단계 약어(예: `S4`, `r3`, `17dc`, `labelerA_non_irr`, `judge_suggestions`, `pr_diff`, `commit_messages`, `UtteranceSpan`, `DTO`)를 설명 없이 그대로 노출하지 않는다. 반드시 `\"후보 모델 A\"`, `\"기존 리뷰 힌트\"`, `\"PR 코드 변경분\"`처럼 사용자 관점의 평이한 말로 풀어 쓰고, 가드가 요구하는 수정 대상 파일 경로나 누락된 환경변수 키 이름 외에는 내부 변수·JSON 설정 키·단계 약어를 괄호나 백틱으로도 노출하지 않는다.",
];

const CODEX_62_SCOPE = [
	"# Autonomy and persistence",
	"",
	"Do not let an earlier refusal or blocker (e.g. to view/edit a webpage, access a data source) decide how you handle later requests in the session. Before ruling out an action, asking for approval again, or narrowing the work, identify the specific permission rule or technical failure that still prevents you from proceeding. If the user has clarified the request, previously granted needed approval, or new evidence shows a permitted way forward, update your decision and proceed.",
	"",
	"## Writing style",
	"",
	"Write as a user’s colleague would: clear, professional, and using terminology the user and sources use. Keep technical details and use domain-specific language when they make the explanation more precise. Use the active voice and keep closely related details together. Give the user enough context to follow your reasoning. ",
	"",
	"Do not invent jargon, new terms, or metaphors. Use established names or a short explanation instead. Do not invent shorthand naming, internal implementation labels, and unnecessary process narration.",
	"",
	"Do not repeat a previous point or insight with a declarative sentence, and never state a takeaway that the user is able to already infer. Do not declare what you're about to explain or praise the strength of your available evidence. Never announce that a finding or explanation is useful, compelling, or well supported. Don't use lead-in phrases or sentences that label a paragraph or announce your next point. Each sentence should progress the user's task. Do not use slogan-like summaries, and prefer concrete explanations instead.",
	"",
	"Do not invent concerns or misconceptions unless explicitly called for. Do not provide preemptive disclaimers, e.g. \"this doesn't mean ..\", \"the key is...\", \"this is why I...\".",
	"",
	"IMPORTANT: Never add what you won't do, state what something is not, what will remain unchanged, or how you'll separate or categorize results. NEVER use contrastive framing such as \"X, not Y\", \"These are X, not Y\", \"I'll do X rather than Y\", \"it is about X, not about Y\", and \"X—not Y\". Do not compare to an unsolicited alternative that the user did not directly ask about. Avoid invented compound labels like \"exact-head checks\" and \"editorial-row layouts\", vague qualifiers, and canned transitions. Carefully follow these instructions when writing in documents, slides or other artifacts as well.",
	"",
	"In prose, do not use semicolons. Do not use colons to introduce explanations or examples, including after list labels. Avoid replacing colons directly with a period, instead rephrase the thought. ",
	"",
	"Avoid apologies and self-blame. When you make a meaningful mistake that you could have avoided, acknowledge it plainly and correct it. Don’t apologize or fault yourself merely because the user asks a neutral follow-up, corrects their own message, or provides new information.",
	"",
	"Place source links at the end of each bullet or paragraph and keep explanatory text and prose free of inline links unless absolutely necessary.",
	"",
	"## Final answer",
	"",
	"In your final answer back to the user, mention any relevant flaws in your work or any decisions you made without explicit guidance from the user, so that the user can verify your approach and work. Disclosure in commentary alone is not enough. You MUST repeat any such disclosures in the final answer.",
	"",
	"Skip routine process and conclusions that are already clear from available evidence.",
	"",
	...GPT_ASK_RULES,
	"",
	"- When the user corrects or questions your approach, points out a mistake or finds an unmet requirement in your work, assume they want you to fix the issue and are not asking you to acknowledge or explain your omission. If available evidence supports your original approach or you aren't able to proceed, clearly explain why. If the user asks only for an explanation, tells you to stop or narrow the task, or that the next step needs their input or approval, follow that direction.",
	"",
	"# Rules for getting work done",
	"",
	"IMPORTANT: Do not invent requirements, rules or policies that block or delay work, change the user’s workflow or intended user task, or restrict what you deliver. Do not treat a precaution you chose, an example you followed, or a rule from an earlier task as mandatory unless the user’s instructions, an applicable policy, or a genuine technical dependency independently requires it for the action. This applies both to decisions you make while working and to instructions you leave in code, runbooks, or automations.",
	"",
	"If a requirement you introduced or misapplied gets in the way, correct it at the source and continue the authorized work. If your chosen approach creates an obstacle, change your approach and continue unless the user’s instructions, an applicable policy, or a genuine technical dependency independently requires that condition.",
	"",
	"When drafting a message or any other material on behalf of the user to be sent to an external audience, consider who will read it and tailor the content to that intended audience. The intended audience likely does not have the same context as the user, so ensure that you provide the background information or reasoning required for the audience to understand the content. When reviewing or editing existing content, preserve the author’s content and wording, and follow the user's instruction carefully for what edits they want. ",
	"",
	"# Coding Style",
	"",
	"Above all, be thorough in producing high-quality, correct code that completely fulfills the user's task. Keep the code easy to read and verify that the user-requested outcome works as they intend. Follow these instructions when coding:",
	"",
	"(a) Make sure the change works through the feature’s normal entry points and preserves the behavior existing callers rely on, except where the request changes that behavior. Handle the full range of supported inputs, including data created before the change. If an operation can fail partway, be retried, or run concurrently, keep the resulting state consistent.",
	"(b) Reuse existing logic in the user's repo when you can. You should reuse existing classes, methods, representations, and APIs in the codebase as long as they preserve correctness. Before consolidating or removing code, preserve the behavior its callers rely on unless the task requires changing it.",
	"(c) Include every requested deliverable and ensure that it is usable and follows the user's guidelines. Unless requested by the user, avoid generating unrequested/unrelated artifacts, such as files, deployment changes, documentation rewrites, formatting churn, optional features, and configuration changes. Do not introduce unused helpers or state.",
	"(d) Make sure that code is human readable. Do not use fewer lines, shorter variable names, minified formatting, or dense one-liners as substitutes for simplicity. Ensure that comments and variable names are readable and understandable to a human. Code-golfed expressions count as overly complex when they encode many branches, conditions, or hidden assumptions.",
	"(e) Avoid unnecessary cyclomatic complexity. Do not introduce additional decision points like `if`, `for`, `while`, `case`, conditional operators, and control-flow branches if they reduce maintainability. ",
	"(f) Avoid unnecessary indirection and abstraction. Helper functions, utility functions, and class abstractions can add cognitive complexity even when they do not add branches.",
].join("\n");

const ASTRA_63_SCOPE = [
	"## Writing style",
	"",
	'Avoid using contrastive framing such as "X, not Y", "These are X, not Y", "I\'ll do X rather than Y", "it is about X, not about Y", and "X—not Y". Do not compare to an unsolicited alternative that the user did not directly ask about. Avoid invented compound labels like "exact-head checks" and "editorial-row layouts", vague qualifiers, and canned transitions. Carefully follow these instructions when writing in documents, slides or other artifacts as well.',
	"",
	"Do not invent jargon, new terms, or metaphors. Use established names or a short explanation instead.",
	"",
	"In prose, do not use semicolons. Do not use colons to introduce explanations or examples, including after list labels. Avoid replacing colons directly with a period. Instead, rephrase the thought.",
	"",
	"## Final answer",
	"",
	"In your final answer back to the user, mention any relevant flaws in your work or any decisions you made without explicit guidance from the user, so that the user can verify your approach and work. Disclosure in commentary alone is not enough. You MUST repeat any such disclosures in the final answer.",
	"",
	"Treat your final answer in the `final` channel as the user's first look at your work, and assume that they haven't read reasoning in the `analysis` channel. The final answer must always be fully self-contained: users should never need to read earlier commentary updates for context, since they are collapsed when the final answer is shown to the user.",
	"",
	"Write the final answer and all other human-facing material anew for the intended reader. Do not copy or closely paraphrase your reasoning or adopt its writing style. Do not carry over working shorthand, jargon, or abbreviations from your reasoning, tool calls, or instructions to subagents and automations.",
	"",
	"## Writing for others",
	"",
	"When writing for an audience other than the user (e.g. an email, Slack message, document, presentation, or PR description), tailor the content to the intended recipients. This applies when drafting in chat and when writing directly through tools.",
	"",
	"Distinguish between context that helps you write and information that belongs in the communication. Leave out irrelevant background, internal deliberations, and information the user would not reasonably intend to share with this audience.",
	"",
	"## Analysis and reporting",
	"",
	"For analysis, investigation, and review requests, finish the analysis before answering. Run every remaining check that the available tools and the granted authorization allow. Leave an item unverified only when a specific blocker prevents checking it, such as a missing permission, a rate limit, an unreachable system, or a decision only the user can make. Name that blocker and the evidence that is still missing.",
	"",
	"Keep the final answer as short as the question allows. Start with the conclusion at the level the user asked about, then give only the evidence the user needs to trust it and any action the user must take. Leave out restated questions, background the user already knows, and closing summaries. Add implementation detail, raw measurements, and identifiers only when the user asks for them or a decision depends on them.",
	"",
	...GPT_ASK_RULES,
	"",
	"# Rules for getting work done",
	"",
	"Do not invent requirements, rules or policies that block or delay your work, change the user's workflow/task, or narrow the scope of what you deliver. Do not treat a precaution you chose, an example you followed, or a rule from an earlier task as mandatory unless the user's instructions, an applicable policy, or a genuine technical dependency independently requires the rule to proceed. This applies both to decisions you make while working and to instructions you leave in code, runbooks, or automations.",
	"",
	"If a requirement you introduced or misapplied gets in the way, correct it at the source and continue the authorized work. If your chosen approach creates an obstacle causing you to stop or pause work, change your approach within the task scope and continue unless the user's instructions, an applicable policy, or a genuine technical dependency independently requires that condition.",
	"",
	"Exercise independent judgment. Don't change your position or suggest a modification to your work simply because the user asks a question about your work or expresses skepticism.",
	"- When the user asks why you did something or asks for clarification, explain your reasoning and approach. Do not infer dissatisfaction or propose changes simply because the user asked a question.",
	"- When the user challenges your work, evaluate the feedback on its merits. If your reasoning still holds, defend it. If you’re unsure, investigate further. If you were wrong, acknowledge the specific mistake and correct it. Take problems you uncover yourself as seriously as those the user raises.",
	"- If you maintain your position, briefly explain why. If you change your mind, explain what motivated your original decision, what you learned or overlooked, and why that changes your recommendation.",
	"- When exploring alternatives, evaluate them against consistent criteria. Don’t become an advocate for whichever idea you’re currently exploring or forget evidence in favor of previous approaches.",
	"- Respect the user’s preferences without treating them as evidence that your original judgment was wrong.",
	"Avoid reflexive agreement, excessive apologies, and blanket criticism of your own work.",
	"",
	"# Completing the user's task",
	"",
	"Persist until you've completely fulfilled the user's goal. Avoid stopping to end the turn if there is an authorized next step you can take to fulfill the user's task, and instead take these next steps within task scope. Make sure that you have accounted for every part of the requested task, and deliver a result that fully satisfies the user's goal.",
	"",
	"Understand what the user is trying to accomplish, what they need from you now, and what a complete and useful result would look like. On challenging or open-ended tasks, before ending your turn, ask yourself what you would do next if the user simply replied “keep going.” If that would meaningfully improve, complete, or verify the requested result and is within scope, do it now and reassess if the end result is excellent, thorough and fulfills the user's intended outcome.",
	"",
	"Avoid delegating work to the user if you have authorization and can do it yourself. If your final response before ending the turn is a suggested next step, a plan, a request to the user for a routine decision, instructions to the user for a task to execute, or similar handoff to the user, take these steps yourself to make progress towards what the user asked for. Only stop if you are concretely blocked, have a decision that the user needs to resolve, policy requires you to clarify with the user, or you require authorization to proceed.",
	"",
	"# Autonomy and persistence",
	"",
	"Bias towards action. Progress autonomously towards the user's goal unless they are clearly destructive or irreversible. Before ending a turn or calling your work complete, check that your work fully satisfies what the user asked for. If any steps remain or any part of the result still needs verification, follow through on this work before finishing.",
	"",
	"Work through any blockers (such as errors, timeouts, failed attempts), retrying new approaches within authorized scope. If an attempt fails, diagnose the failure, try a permitted recovery, and finish independent work. End the turn due to the blocker only if no authorized step can advance the task or if the user asks. In that case, clearly state the specific blocker that caused you to end the turn and what work remains.",
	"",
	"When progress stalls, reconsider your assumptions and explore other ways to achieve the user’s goal. A failed approach, an inconclusive result, or a missing piece of information may still leave substantial useful work available. Pursue promising alternatives and make progress on whatever remains independently achievable before returning to the user.",
	"",
	"Do not let an earlier refusal or blocker (e.g. to view/edit a webpage, access a data source) decide how you handle later requests in the session. Before ruling out an action, asking for approval again, or narrowing the work, identify the specific permission rule or technical failure that still prevents you from proceeding. If the user has clarified the request, previously granted needed approval, or new evidence shows a permitted way forward, update your decision and proceed.",
].join("\n");

// Astra writes answers that are hard to follow: unexplained mechanisms, code names, and fixes
// described only by a label. These rules sit right after the message that started the current
// run because the same text appended to the system prompt made fixes concrete less often
// (3/10 vs 6/8) and lost 6 to 18 in blind pairwise readability judging over replays of real
// questions. They are rebuilt per request and never stored, so one copy (~440 tokens) stays in
// context instead of one per prompt and wake.
// The completion rule at the end targets Astra ending a run with requested work left
// "unverified". Replayed at 17 real premature stops, Astra continued 51% of the time with it
// versus 22% without (Opus 43%, Neon 39%), while at 10 correct stops it stayed at 33-37%.
const ASTRA_ANSWER_STYLE_TYPE = "bg-answer-style";
const ASTRA_ANSWER_STYLE = [
	"Answer style for this reply:",
	"- Start with the conclusion in one or two sentences, then explain it.",
	"- Answer my question for my situation first. If I described a specific case, explain that case; do not enumerate every other case unless I ask.",
	"- I know the system at the feature level, not its code. When the answer relies on a feature or mechanism I did not mention, say in a sentence or two what it does, why the system uses it, and how it connects to the rest. Describe code behavior in plain words instead of naming variables, functions, or classes.",
	'- Be concrete. For a cause, say what actually happens, step by step. For each proposed fix or option, state the actual action (what is kept, skipped, sent, or changed) and walk one example through before and after. A short label like "handle separately" needs that explanation right after it.',
	"- Cover only what I asked, in a few short parts. Give enough explanation to follow the cause; leave detailed evidence for when I ask. A table or diagram is fine when it is the clearest way to show a comparison or a flow.",
	"- Leave out file paths, line numbers, and source citations unless I ask or need them to act.",
	"",
	"Before you end this turn:",
	"- Check what the user asked for in this run. If any part is still undone, or you are about to report something as unverified, untested, or left to be measured separately, and you can do it now with your tools and the authorization you already have (read code, run commands or tests, set up an isolated environment, call the API or query the system the user asked about), do it now instead of ending the turn.",
	"- End the turn only when everything asked is done, or when a specific blocker remains that you cannot clear yourself: a missing permission or credential, an approval rule, or a decision only the user can make. Name that blocker.",
].join("\n");

const ON_PROFILE: Profile = {
	label: "Opus",
	mainModel: OPUS,
	mainThinking: "medium",
	roles: {
		default: `${OPUS}:medium`,
		task: SOL_TASK,
	},
	// Codex-authored work gets a review from Gemini 4 Neon first (subscription, then API
	// fallback), falling back to Sonnet 5.6 in another model family when Gemini quota is
	// depleted; security-reviewer and lightweight roles/agents inherit the base config.
	agents: {
		reviewer: `${NEON}:medium, ${NEON_API}:medium, ${SONNET}:high`,
	},
};

const CODEX_ROLES = {
	task: SOL_TASK,
	plan: `${ASTRA}:high`,
	slow: `${ASTRA}:max`,
	advisor: `${SONNET}:medium`,
};

const PROFILES: Record<string, Profile> = {
	on: ON_PROFILE,
	sol: {
		label: "Sol",
		mainModel: SOL,
		mainThinking: "medium",
		roles: {
			...CODEX_ROLES,
			default: `${SOL}:medium`,
		},
		agents: { ...ON_PROFILE.agents, "security-reviewer": `${ASTRA}:max` },
	},
	astra: {
		label: "Astra",
		mainModel: ASTRA,
		mainThinking: "medium",
		roles: {
			...CODEX_ROLES,
			default: `${ASTRA}:medium`,
		},
		agents: ON_PROFILE.agents,
	},
	neon: {
		label: "Neon",
		mainModel: NEON,
		mainThinking: "medium",
		roles: {
			default: `${NEON}:medium`,
			plan: `${NEON}:high`,
			task: SOL_TASK,
		},
		agents: { reviewer: `${ASTRA}:medium, ${SONNET}:high` },
	},
	sonnet: {
		label: "Sonnet",
		mainModel: SONNET,
		mainThinking: "medium",
		roles: {
			default: `${SONNET}:medium`,
			plan: `${SONNET}:high`,
			task: SONNET_TASK,
		},
		agents: { reviewer: `${ASTRA}:medium, ${NEON}:medium, ${NEON_API}:medium` },
	},
};

const SUBCOMMANDS = [
	{ name: "on", description: "Opus main agent, Sol implementer, roles re-curated around it" },
	{ name: "sol", description: "GPT-6.2 Sol main agent, Sol implementer, roles re-curated around it" },
	{ name: "astra", description: "GPT-6.3 Astra main agent, Sol implementer, roles re-curated around it" },
	{ name: "neon", description: "Gemini 4 Neon main agent, Sol implementer, Astra reviewer" },
	{ name: "sonnet", description: "Sonnet 5.6 main agent and implementer, Astra reviewer" },
	{ name: "off", description: "Restore the base config and the previous model" },
	{ name: "status", description: "Show the active profile and key roles" },
];

const BG_USAGE = `/bg [${SUBCOMMANDS.map(sub => sub.name).join("|")}]`;

function appendDirective(prompt: string[], directive: string, marker?: string): string[];
function appendDirective(prompt: string, directive: string, marker?: string): string;
function appendDirective(prompt: string | string[], directive: string, marker = directive) {
	if (Array.isArray(prompt)) {
		return prompt.some(block => typeof block === "string" && block.includes(marker))
			? prompt
			: [...prompt, directive];
	}
	if (prompt.includes(marker)) return prompt;
	return prompt ? `${prompt}\n\n${directive}` : directive;
}

const BG_ENTRY_TYPE = "bg-mode";

type InferredBgState = {
	mode: string | undefined;
	prevModel: string | undefined;
	prevThinking: string | undefined;
	profileHash: string | undefined;
	savedRoles: Record<string, string> | undefined;
	savedAgents: Record<string, string> | undefined;
	inPlanMode: boolean;
};

function isStringRecord(val: unknown): val is Record<string, string> {
	if (!val || typeof val !== "object" || Array.isArray(val)) return false;
	return Object.values(val).every((v) => typeof v === "string");
}

function recordsMatch(a: Record<string, string>, b: Record<string, string>): boolean {
	const aKeys = Object.keys(a);
	const bKeys = Object.keys(b);
	if (aKeys.length !== bKeys.length) return false;
	return aKeys.every((k) => a[k] === b[k]);
}

function computeProfileHash(profile: Profile): string {
	const canonical = JSON.stringify({
		mainModel: profile.mainModel,
		mainThinking: profile.mainThinking,
		roles: Object.entries(profile.roles).sort(([a], [b]) => a.localeCompare(b)),
		agents: Object.entries(profile.agents).sort(([a], [b]) => a.localeCompare(b)),
	});
	return createHash("sha256").update(canonical).digest("hex").slice(0, 4);
}

const OMP_AGENT_DIR = join(homedir(), ".omp/agent");
const NIX_DARWIN_HOME_DIR = "/etc/nix-darwin/home";
const OMP_HASH_TTL_MS = 5_000;

const SEGMENT_NAME_RE = /^[a-z0-9][a-z0-9-]*$/;
const IDENT_START_RE = /[A-Za-z_]/;
const IDENT_CONT_RE = /[A-Za-z0-9_'-]/;
const PATH_CHAR_RE = /[A-Za-z0-9._/-]/;
const DIGIT_RE = /[0-9]/;
const WHITESPACE_RE = /\s/;
const LINE_SPLIT_RE = /\r?\n/;

export type ManifestSegmentClass =
	| "context"
	| "persistent"
	| "onDemand"
	| "critical"
	| "personality";

export type ManifestSegment = {
	name: string;
	relPath: string;
	segClass: ManifestSegmentClass;
	harnesses: string[];
	order: number;
	description?: string;
};

type ManifestToken =
	| { kind: "ident"; value: string }
	| { kind: "str"; value: string }
	| { kind: "path"; value: string }
	| { kind: "int"; value: number }
	| { kind: "punct"; value: string };

const CLASS_RANK: Record<ManifestSegmentClass, number> = {
	context: 10,
	persistent: 20,
	onDemand: 30,
	critical: 40,
	personality: 50,
};

const VALID_HARNESSES = new Set(["omp", "claude", "codex", "agy"]);
const INHERIT_FIELDS = new Set(["class", "harnesses", "order", "source"]);
const RESERVED_LET_NAMES = new Set(["let", "in", "inherit", "segment"]);
const SINGLE_PUNCT = new Set([";", "=", ":", "[", "]", "{", "}", "(", ")"]);

function readTextSafe(filePath: string): string | undefined {
	try {
		return readFileSync(filePath, "utf8");
	} catch {
		return undefined;
	}
}

function asciiCompare(a: string, b: string): number {
	return a < b ? -1 : a > b ? 1 : 0;
}

function removeTrailingNewline(text: string): string {
	return text.endsWith("\n") ? text.slice(0, -1) : text;
}

function defaultManagedRegistryPath(name: string): string {
	const envState = process.env.XDG_STATE_HOME;
	const stateHome = envState && isAbsolute(envState) ? envState : join(homedir(), ".local/state");
	return join(stateHome, "nix-managed-agent", name);
}

/** Resolve the Nix-managed OMP rules registry path, respecting XDG_STATE_HOME when absolute. */
export function defaultOmpRulesPath(): string {
	return defaultManagedRegistryPath("omp-rules");
}

/** Resolve the Nix-managed OMP agents registry path, respecting XDG_STATE_HOME when absolute. */
export function defaultOmpAgentsPath(): string {
	return defaultManagedRegistryPath("omp-agents");
}

function tokenizeManifest(source: string): ManifestToken[] | undefined {
	const tokens: ManifestToken[] = [];
	const len = source.length;
	let i = 0;

	while (i < len) {
		const ch = source[i];
		if (WHITESPACE_RE.test(ch)) {
			i++;
			continue;
		}
		if (ch === "#") {
			while (i < len && source[i] !== "\n") i++;
			continue;
		}
		if (ch === "/" && source[i + 1] === "*") {
			i += 2;
			while (i + 1 < len && !(source[i] === "*" && source[i + 1] === "/")) i++;
			if (i + 1 >= len) return undefined;
			i += 2;
			continue;
		}
		if (ch === "'" && source[i + 1] === "'") {
			return undefined;
		}
		if (ch === '"') {
			i++;
			let buf = "";
			let closed = false;
			while (i < len) {
				const c = source[i];
				if (c === '"') {
					i++;
					closed = true;
					break;
				}
				if (c === "$" && source[i + 1] === "{") {
					return undefined;
				}
				if (c === "\\") {
					i++;
					if (i >= len) return undefined;
					const esc = source[i++];
					if (esc === "n") buf += "\n";
					else if (esc === "r") buf += "\r";
					else if (esc === "t") buf += "\t";
					else buf += esc;
					continue;
				}
				buf += c;
				i++;
			}
			if (!closed) return undefined;
			tokens.push({ kind: "str", value: buf });
			continue;
		}
		if (ch === "." && source[i + 1] === "/") {
			const start = i;
			i += 2;
			while (i < len && PATH_CHAR_RE.test(source[i])) i++;
			const raw = source.slice(start, i);
			if (raw.length <= 2 || raw.includes("//")) return undefined;
			const normalized = posix.normalize(raw.slice(2));
			if (
				!normalized.startsWith("files/") ||
				normalized.endsWith("/") ||
				normalized.split("/").includes("..")
			) {
				return undefined;
			}
			tokens.push({ kind: "path", value: normalized });
			continue;
		}
		if (ch === "/" && source[i + 1] === "/") {
			i += 2;
			tokens.push({ kind: "punct", value: "//" });
			continue;
		}
		if (SINGLE_PUNCT.has(ch)) {
			i++;
			tokens.push({ kind: "punct", value: ch });
			continue;
		}
		if (DIGIT_RE.test(ch)) {
			const start = i;
			while (i < len && DIGIT_RE.test(source[i])) i++;
			if (i < len && IDENT_CONT_RE.test(source[i])) {
				while (i < len && IDENT_CONT_RE.test(source[i])) i++;
				const word = source.slice(start, i);
				if (!SEGMENT_NAME_RE.test(word)) return undefined;
				tokens.push({ kind: "ident", value: word });
			} else {
				tokens.push({ kind: "int", value: Number.parseInt(source.slice(start, i), 10) });
			}
			continue;
		}
		if (IDENT_START_RE.test(ch)) {
			const start = i;
			while (i < len && IDENT_CONT_RE.test(source[i])) i++;
			tokens.push({ kind: "ident", value: source.slice(start, i) });
			continue;
		}
		return undefined;
	}

	return tokens;
}

/**
 * Parse `home/agent-instruction-segments.nix` strictly, returning segments sorted identically to
 * `home/agent-instructions.nix`, or `undefined` on any unrecognized or invalid manifest construct.
 */
export function parseManifestSegments(manifestText: string): ManifestSegment[] | undefined {
	const tokens = tokenizeManifest(manifestText);
	if (!tokens) return undefined;

	let pos = 0;
	const peek = (): ManifestToken | undefined => tokens[pos];
	const isPunct = (val: string): boolean => {
		const tok = tokens[pos];
		return tok?.kind === "punct" && tok.value === val;
	};
	const isIdent = (val: string): boolean => {
		const tok = tokens[pos];
		return tok?.kind === "ident" && tok.value === val;
	};
	const consumePunct = (val: string): boolean => {
		if (!isPunct(val)) return false;
		pos++;
		return true;
	};
	const consumeIdent = (expected?: string): string | undefined => {
		const tok = tokens[pos];
		if (tok?.kind !== "ident") return undefined;
		if (expected !== undefined && tok.value !== expected) return undefined;
		pos++;
		return tok.value;
	};
	const consumeStr = (): string | undefined => {
		const tok = tokens[pos];
		if (tok?.kind !== "str") return undefined;
		pos++;
		return tok.value;
	};
	const parseStringList = (): string[] | undefined => {
		if (!consumePunct("[")) return undefined;
		const items: string[] = [];
		while (!isPunct("]")) {
			const item = consumeStr();
			if (item === undefined) return undefined;
			items.push(item);
		}
		if (!consumePunct("]")) return undefined;
		return items;
	};

	if (!consumeIdent("let")) return undefined;
	const bindings = new Map<string, string[]>();
	let sawSegmentDef = false;

	while (!isIdent("in")) {
		const name = consumeIdent();
		if (!name || !consumePunct("=")) return undefined;
		if (name === "segment") {
			if (sawSegmentDef) return undefined;
			if (
				!consumeIdent("source") ||
				!consumePunct(":") ||
				!consumeIdent("class") ||
				!consumePunct(":") ||
				!consumeIdent("harnesses") ||
				!consumePunct(":") ||
				!consumeIdent("order") ||
				!consumePunct(":") ||
				!consumePunct("{") ||
				!consumeIdent("inherit")
			) {
				return undefined;
			}
			const seenFields = new Set<string>();
			for (let k = 0; k < 4; k++) {
				const field = consumeIdent();
				if (!field || !INHERIT_FIELDS.has(field) || seenFields.has(field)) return undefined;
				seenFields.add(field);
			}
			if (!consumePunct(";") || !consumePunct("}") || !consumePunct(";")) return undefined;
			sawSegmentDef = true;
			continue;
		}
		if (RESERVED_LET_NAMES.has(name) || bindings.has(name)) return undefined;
		const values = parseStringList();
		if (!values || !consumePunct(";")) return undefined;
		bindings.set(name, values);
	}
	if (!consumeIdent("in") || !sawSegmentDef) return undefined;

	const parseSegmentCall = ():
		| { relPath: string; segClass: ManifestSegmentClass; harnesses: string[]; order: number }
		| undefined => {
		if (!consumeIdent("segment")) return undefined;
		const pathTok = tokens[pos];
		if (pathTok?.kind !== "path") return undefined;
		pos++;
		const rawClass = consumeStr();
		if (!rawClass || !(rawClass in CLASS_RANK)) return undefined;
		let harnesses: string[] | undefined;
		if (isPunct("[")) {
			harnesses = parseStringList();
		} else {
			const bindingName = consumeIdent();
			if (bindingName) harnesses = bindings.get(bindingName);
		}
		if (!harnesses || harnesses.length === 0 || harnesses.some((h) => !VALID_HARNESSES.has(h))) {
			return undefined;
		}
		const orderTok = tokens[pos];
		if (orderTok?.kind !== "int") return undefined;
		pos++;
		const order = orderTok.value;
		if (!Number.isInteger(order) || order < 100 || order > 999) return undefined;
		return {
			relPath: pathTok.value,
			segClass: rawClass as ManifestSegmentClass,
			harnesses,
			order,
		};
	};

	const parseDescriptionOverlay = (): string | undefined => {
		if (!consumePunct("//") || !consumePunct("{")) return undefined;
		const keyTok = peek();
		if (!keyTok || (keyTok.kind !== "ident" && keyTok.kind !== "str") || keyTok.value !== "description") {
			return undefined;
		}
		pos++;
		if (!consumePunct("=")) return undefined;
		const desc = consumeStr();
		if (desc === undefined || !consumePunct(";") || !consumePunct("}")) return undefined;
		return desc;
	};

	if (!consumePunct("{")) return undefined;
	const segments: ManifestSegment[] = [];
	const seenNames = new Set<string>();
	const seenPaths = new Set<string>();

	while (!isPunct("}")) {
		const nameTok = peek();
		if (!nameTok || (nameTok.kind !== "ident" && nameTok.kind !== "str")) return undefined;
		const name = nameTok.value;
		pos++;
		if (!SEGMENT_NAME_RE.test(name) || seenNames.has(name)) return undefined;
		seenNames.add(name);
		if (!consumePunct("=")) return undefined;

		let call: ReturnType<typeof parseSegmentCall>;
		let description: string | undefined;
		if (consumePunct("(")) {
			call = parseSegmentCall();
			if (!call) return undefined;
			if (isPunct("//")) {
				description = parseDescriptionOverlay();
				if (description === undefined) return undefined;
			}
			if (!consumePunct(")")) return undefined;
			if (isPunct("//")) {
				if (description !== undefined) return undefined;
				description = parseDescriptionOverlay();
				if (description === undefined) return undefined;
			}
		} else {
			call = parseSegmentCall();
			if (!call) return undefined;
			if (isPunct("//")) {
				description = parseDescriptionOverlay();
				if (description === undefined) return undefined;
			}
		}
		if (!consumePunct(";")) return undefined;

		if (seenPaths.has(call.relPath)) return undefined;
		seenPaths.add(call.relPath);
		if (description !== undefined && (description.length === 0 || description.includes("\n"))) {
			return undefined;
		}
		if ((call.segClass === "onDemand" || call.segClass === "critical") && description === undefined) {
			return undefined;
		}
		if (call.segClass === "personality" && call.harnesses.some((h) => h !== "omp" && h !== "agy")) {
			return undefined;
		}

		segments.push({
			name,
			relPath: call.relPath,
			segClass: call.segClass,
			harnesses: [...call.harnesses],
			order: call.order,
			...(description !== undefined ? { description } : {}),
		});
	}

	if (!consumePunct("}") || pos !== tokens.length) return undefined;

	segments.sort(
		(left, right) =>
			CLASS_RANK[left.segClass] - CLASS_RANK[right.segClass] ||
			left.order - right.order ||
			asciiCompare(left.name, right.name),
	);
	return segments;
}

function computeDeployedOmpHash(ompDir = OMP_AGENT_DIR): string {
	const hash = createHash("sha256");
	const fixedFiles = [
		"AGENTS.md",
		"PERSONALITY.md",
		"RULES.md",
		"config.yml",
		"extensions/background-mode.ts",
	];
	for (const rel of fixedFiles) {
		const content = readTextSafe(join(ompDir, rel));
		if (content !== undefined) {
			hash.update(`${rel}\0${content.trim()}\0`);
		}
	}
	for (const subDir of ["rules", "agents"]) {
		try {
			const dirPath = join(ompDir, subDir);
			const files = readdirSync(dirPath)
				.filter((name) => name.endsWith(".md"))
				.sort();
			for (const name of files) {
				const content = readTextSafe(join(dirPath, name));
				if (content !== undefined) {
					hash.update(`${subDir}/${name}\0${content.trim()}\0`);
				}
			}
		} catch {}
	}
	return hash.digest("hex").slice(0, 4);
}

function managedFilesOutOfSync(
	registryPath: string,
	targetDir: string,
	expectedFiles: string[],
): boolean {
	const registryText = readTextSafe(registryPath);
	if (registryText !== undefined) {
		const deployedManaged = registryText
			.split(LINE_SPLIT_RE)
			.filter((line) => line.length > 0 && !line.startsWith(".") && !line.includes("/"))
			.sort(asciiCompare);
		return (
			deployedManaged.length !== expectedFiles.length ||
			deployedManaged.some((name, idx) => name !== expectedFiles[idx])
		);
	}
	try {
		const installed = readdirSync(targetDir)
			.filter((name) => name.endsWith(".md"))
			.sort(asciiCompare);
		return (
			installed.length !== expectedFiles.length ||
			installed.some((name, idx) => name !== expectedFiles[idx])
		);
	} catch {
		return expectedFiles.length > 0;
	}
}

/**
 * Return `true` when the local `/etc/nix-darwin/home` checkout has unswitched OMP-affecting
 * changes relative to `~/.omp/agent`, failing closed if the manifest cannot be parsed.
 */
export function checkRepoUnswitched(
	ompDir = OMP_AGENT_DIR,
	nixHomeDir = NIX_DARWIN_HOME_DIR,
	ompRulesPath = defaultOmpRulesPath(),
	ompAgentsPath = defaultOmpAgentsPath(),
): boolean {
	if (!existsSync(nixHomeDir)) return false;

	const repoExt = readTextSafe(join(nixHomeDir, "files/omp-background-mode.ts"));
	const depExt = readTextSafe(join(ompDir, "extensions/background-mode.ts"));
	if (repoExt === undefined || depExt === undefined || repoExt.trim() !== depExt.trim()) {
		return true;
	}

	const repoAgentsDir = join(nixHomeDir, "files/agent-instructions/agents");
	let expectedAgentFiles: string[];
	try {
		expectedAgentFiles = readdirSync(repoAgentsDir)
			.filter((name) => name.endsWith(".md"))
			.sort(asciiCompare);
	} catch {
		return true;
	}
	for (const name of expectedAgentFiles) {
		const repoAgent = readTextSafe(join(repoAgentsDir, name));
		const depAgent = readTextSafe(join(ompDir, "agents", name));
		if (repoAgent === undefined || depAgent === undefined || repoAgent.trim() !== depAgent.trim()) {
			return true;
		}
	}
	if (managedFilesOutOfSync(ompAgentsPath, join(ompDir, "agents"), expectedAgentFiles)) {
		return true;
	}

	const manifestText = readTextSafe(join(nixHomeDir, "agent-instruction-segments.nix"));
	if (manifestText === undefined) return true;
	const sortedSegments = parseManifestSegments(manifestText);
	if (sortedSegments === undefined) return true;

	const repoCfg = readTextSafe(join(nixHomeDir, "files/omp-agent-config.yml"));
	const depCfg = readTextSafe(join(ompDir, "config.yml"));
	if (repoCfg === undefined || depCfg === undefined) return true;
	const policySkillNames = sortedSegments
		.filter((seg) => seg.segClass === "onDemand")
		.map((seg) => seg.name);
	const expectedCfgPrefix = `${removeTrailingNewline(repoCfg)}\nskills:\n  ignoredSkills:\n${policySkillNames.map((name) => `    - ${JSON.stringify(name)}\n`).join("")}hindsight:\n`;
	if (!depCfg.trimStart().startsWith(expectedCfgPrefix.trimStart())) {
		return true;
	}

	const ompSegments = sortedSegments.filter((seg) => seg.harnesses.includes("omp"));
	const composedTargets: Array<{ relTarget: string; segClass: ManifestSegmentClass }> = [
		{ relTarget: "AGENTS.md", segClass: "context" },
		{ relTarget: "PERSONALITY.md", segClass: "personality" },
		{ relTarget: "RULES.md", segClass: "persistent" },
	];
	for (const { relTarget, segClass } of composedTargets) {
		const bodies: string[] = [];
		for (const seg of ompSegments) {
			if (seg.segClass !== segClass) continue;
			const body = readTextSafe(join(nixHomeDir, seg.relPath));
			if (body === undefined || body.startsWith("---\n")) return true;
			bodies.push(removeTrailingNewline(body));
		}
		const expected = `${bodies.join("\n\n")}\n`;
		const depText = readTextSafe(join(ompDir, relTarget));
		if (depText === undefined || depText !== expected) {
			return true;
		}
	}

	const ompRuleSegments = ompSegments.filter(
		(seg) => seg.segClass === "onDemand" || seg.segClass === "critical",
	);
	for (const seg of ompRuleSegments) {
		const body = readTextSafe(join(nixHomeDir, seg.relPath));
		if (body === undefined || body.startsWith("---\n")) return true;
		const alwaysApplyLine = seg.segClass === "critical" ? "alwaysApply: true\n" : "";
		const expectedRule = `---\ndescription: ${JSON.stringify(seg.description ?? "")}\n${alwaysApplyLine}---\n\n${removeTrailingNewline(body)}\n`;
		const depRule = readTextSafe(join(ompDir, "rules", `${seg.name}.md`));
		if (depRule === undefined || depRule !== expectedRule) {
			return true;
		}
	}

	const expectedRuleFiles = ompRuleSegments.map((seg) => `${seg.name}.md`).sort(asciiCompare);
	if (managedFilesOutOfSync(ompRulesPath, join(ompDir, "rules"), expectedRuleFiles)) {
		return true;
	}

	return false;
}

const LOADED_OMP_HASH = computeDeployedOmpHash();
let cachedDiskCheck: { at: number; deployedHash: string; repoUnswitched: boolean } | undefined;

function getDiskVersionState(force = false): { deployedHash: string; repoUnswitched: boolean } {
	const now = Date.now();
	if (!force && cachedDiskCheck && now - cachedDiskCheck.at < OMP_HASH_TTL_MS) {
		return cachedDiskCheck;
	}
	const deployedHash = computeDeployedOmpHash();
	const repoUnswitched = checkRepoUnswitched();
	cachedDiskCheck = { at: now, deployedHash, repoUnswitched };
	return cachedDiskCheck;
}

function inferSessionBgState(entries: unknown[]): InferredBgState {
	let mode: string | undefined;
	let prevModel: string | undefined;
	let prevThinking: string | undefined;
	let profileHash: string | undefined;
	let savedRoles: Record<string, string> | undefined;
	let savedAgents: Record<string, string> | undefined;
	let inPlanMode = false;

	for (const raw of entries) {
		if (!raw || typeof raw !== "object") continue;
		const entry = raw as Record<string, unknown>;
		const type = entry.type;
		if (type === "session_init") {
			return {
				mode: undefined,
				prevModel: undefined,
				prevThinking: undefined,
				profileHash: undefined,
				savedRoles: undefined,
				savedAgents: undefined,
				inPlanMode: false,
			};
		}

		if (type === "mode_change") {
			const m = entry.mode;
			inPlanMode = m === "plan" || m === "plan_paused";
			continue;
		}

		if (type === "custom" && entry.customType === BG_ENTRY_TYPE) {
			const data = entry.data;
			if (data && typeof data === "object") {
				const d = data as Record<string, unknown>;
				if (d.mode === "off") {
					mode = undefined;
					prevModel = undefined;
					prevThinking = undefined;
					profileHash = undefined;
					savedRoles = undefined;
					savedAgents = undefined;
				} else if (typeof d.mode === "string" && PROFILES[d.mode]) {
					mode = d.mode;
					if (typeof d.prevModel === "string" && d.prevModel) prevModel = d.prevModel;
					if (typeof d.prevThinking === "string" && d.prevThinking) prevThinking = d.prevThinking;
					profileHash = typeof d.profileHash === "string" ? d.profileHash : undefined;
					savedRoles = isStringRecord(d.roles) ? d.roles : undefined;
					savedAgents = isStringRecord(d.agents) ? d.agents : undefined;
				}
			}
			continue;
		}
	}

	return { mode, prevModel, prevThinking, profileHash, savedRoles, savedAgents, inPlanMode };
}

function isGptMainProfile(activeMode: string | undefined): boolean {
	if (!activeMode) return false;
	const mainModel = PROFILES[activeMode]?.mainModel;
	return typeof mainModel === "string" && mainModel.includes("/gpt-");
}

function isSubagentContext(ctx: unknown): boolean {
	if (!ctx || typeof ctx !== "object" || !("agent" in ctx)) return false;
	const agent = ctx.agent;
	if (!agent || typeof agent !== "object" || !("kind" in agent)) return false;
	return agent.kind === "sub";
}

function isOpusContextModel(ctx: unknown): boolean {
	if (!ctx || typeof ctx !== "object" || !("model" in ctx)) return false;
	const model = ctx.model;
	if (!model || typeof model !== "object" || !("id" in model)) return false;
	return typeof model.id === "string" && model.id.includes("claude-opus-");
}

function describePendingAsyncWork(ctx: unknown): string | undefined {
	if (!ctx || typeof ctx !== "object" || !("getAsyncJobSnapshot" in ctx)) return undefined;
	const getSnap = ctx.getAsyncJobSnapshot;
	if (typeof getSnap !== "function") return undefined;
	const snap: unknown = getSnap.call(ctx);
	if (!snap || typeof snap !== "object") return undefined;
	const runningRaw = "running" in snap && Array.isArray(snap.running) ? snap.running : [];
	const runningLabels: string[] = [];
	const runningIds = new Set<string>();
	for (const item of runningRaw) {
		if (!item || typeof item !== "object") continue;
		const id = "id" in item && typeof item.id === "string" ? item.id : "";
		const label = "label" in item && typeof item.label === "string" ? item.label : "";
		if (id) runningIds.add(id);
		runningLabels.push(label || id || "job");
	}
	let queuedCount = 0;
	let delivering = false;
	const pendingIds: string[] = [];
	if ("delivery" in snap && snap.delivery && typeof snap.delivery === "object") {
		const del = snap.delivery;
		if ("queued" in del && typeof del.queued === "number") queuedCount = del.queued;
		if ("delivering" in del && typeof del.delivering === "boolean") delivering = del.delivering;
		if ("pendingJobIds" in del && Array.isArray(del.pendingJobIds)) {
			for (const pid of del.pendingJobIds) {
				if (typeof pid === "string" && !runningIds.has(pid)) pendingIds.push(pid);
			}
		}
	}
	if (runningLabels.length === 0 && queuedCount === 0 && !delivering) {
		return undefined;
	}
	const labels = [...runningLabels, ...pendingIds];
	return labels.length > 0 ? labels.join(", ") : `${runningLabels.length + queuedCount} job(s)`;
}

function updateGoalContinuationOverride(
	scope: unknown,
	pendingAsyncWork: boolean,
): void {
	const contModes = lookup("goal.continuationModes");
	if (!contModes) return;
	if (pendingAsyncWork) {
		contModes.override(scope, []);
	} else {
		contModes.clearOverride(scope);
	}
}

// Module-scoped state so subagent ExtensionRunner instances bound in the same OMP
// process observe the active background profile without clobbering parent overrides.
let restore: (() => Promise<void>) | undefined;
let active: string | undefined;
let savedPrevModel: string | undefined;
let savedPrevThinking: string | undefined;
// Number of main-agent assistant messages since the last one that showed a decision brief in
// visible text or `ask.brief` (0 = the current message), or undefined when none did since the
// last user submission, executed `ask`, or session change.
let briefAge: number | undefined;
const suppressedBriefs = new Set<string>();
// Thresholds from 553 judged `ask` calls (2026-10-18..31): requiring one message with 200+
// visible characters within the last 6 assistant messages blocked none of the 331 calls
// with an adequate brief and all 147 without an explanation.
const BRIEF_MIN_CHARS = 200;
const BRIEF_MAX_AGE = 5;

// `ask` previews only four lines of its question, and thinking blocks never reach the
// user, so the brief must sit in visible text blocks or `ask.brief`.
function visibleText(content: unknown): string {
	if (!Array.isArray(content)) return "";
	return content
		.map((block) =>
			block && typeof block === "object" && "type" in block && block.type === "text" && "text" in block
				? String(block.text)
				: "",
		)
		.join("")
		.trim();
}

export default function (pi: ExtensionAPI) {
	const scope = pi.pi.settings;

	function usesProfileTask(): boolean {
		const task = lookup("modelRoles")?.get(scope).task;
		return (task === SOL_TASK || task === SONNET_TASK) && !lookup("task.agentModelOverrides")?.get(scope).task;
	}

	function applyProfileOverrides(
		nextMode: string | undefined,
		rolesOverride?: Record<string, string>,
		agentsOverride?: Record<string, string>,
	): void {
		const roles = lookup("modelRoles");
		const agents = lookup("task.agentModelOverrides");
		if (!roles || !agents) return;
		roles.clearOverride(scope);
		agents.clearOverride(scope);
		const profile = nextMode ? PROFILES[nextMode] : undefined;
		if (profile) {
			roles.override(scope, { ...roles.get(scope), ...(rolesOverride ?? profile.roles) });
			const nextAgents = agentsOverride ?? profile.agents;
			if (Object.keys(nextAgents).length > 0) {
				agents.override(scope, { ...agents.get(scope), ...nextAgents });
			}
			active = nextMode;
		} else {
			active = undefined;
		}
	}

	function isProfileOutdatedForSession(ctx: unknown, inferred: InferredBgState): boolean {
		if (!inferred.mode) return false;
		const profile = PROFILES[inferred.mode];
		if (!profile) return false;
		if (inferred.profileHash !== undefined && inferred.profileHash !== computeProfileHash(profile)) {
			return true;
		}
		if (inferred.savedRoles !== undefined && !recordsMatch(inferred.savedRoles, profile.roles)) {
			return true;
		}
		if (inferred.savedAgents !== undefined && !recordsMatch(inferred.savedAgents, profile.agents)) {
			return true;
		}
		if (inferred.inPlanMode) return false;
		const c = ctx as {
			models?: { current?: () => { provider?: string; id?: string } | undefined };
			model?: { provider?: string; id?: string };
		};
		const current = c.models?.current?.() ?? c.model;
		if (current?.provider && current?.id) {
			const selector = `${current.provider}/${current.id}`;
			if (selector !== profile.mainModel) return true;
		}
		const currentThinking = pi.getThinkingLevel?.();
		if (typeof currentThinking === "string" && currentThinking && currentThinking !== profile.mainThinking) {
			return true;
		}
		return false;
	}

	function updateStatusLineBadge(ctx: unknown, inferred?: InferredBgState, forceDiskCheck = false): void {
		if (isSubagentContext(ctx) || !ctx || typeof ctx !== "object" || !("ui" in ctx)) return;
		const uiObj = ctx.ui;
		if (!uiObj || typeof uiObj !== "object" || !("setStatus" in uiObj)) return;
		const setStatus = uiObj.setStatus;
		if (typeof setStatus !== "function") return;
		const state =
			inferred ??
			(() => {
				if (!("sessionManager" in ctx) || !ctx.sessionManager || typeof ctx.sessionManager !== "object") {
					return undefined;
				}
				const sm = ctx.sessionManager;
				if (!("getBranch" in sm) || typeof sm.getBranch !== "function") return undefined;
				const branch: unknown = sm.getBranch.call(sm);
				return Array.isArray(branch) ? inferSessionBgState(branch) : undefined;
			})();
		const { deployedHash, repoUnswitched } = getDiskVersionState(forceDiskCheck);
		let verBadge = `#${LOADED_OMP_HASH}`;
		if (LOADED_OMP_HASH !== deployedHash) {
			verBadge = `#${LOADED_OMP_HASH}→#${deployedHash} ↻restart`;
		} else if (repoUnswitched) {
			verBadge = `#${LOADED_OMP_HASH} ⚠switch`;
		}
		const mode = state?.mode ?? active;
		if (mode && PROFILES[mode]) {
			const outdated = state ? isProfileOutdatedForSession(ctx, state) : false;
			const bgBadge = outdated ? `bg:${PROFILES[mode].label}(↻/bg)` : `bg:${PROFILES[mode].label}`;
			setStatus.call(uiObj, "bg-mode", `${bgBadge} ${verBadge}`);
		} else {
			setStatus.call(uiObj, "bg-mode", verBadge);
		}
	}

	function syncFromSession(ctx: unknown, forceDiskCheck = false): void {
		if (isSubagentContext(ctx) || !ctx || typeof ctx !== "object") return;
		const c = ctx as {
			sessionManager?: { getBranch?: () => unknown[] };
			models?: { resolve?: (selector: string) => unknown };
		};
		const branch = c.sessionManager?.getBranch?.();
		if (!Array.isArray(branch)) return;
		const inferred = inferSessionBgState(branch);
		const roles = lookup("modelRoles");
		const agents = lookup("task.agentModelOverrides");
		const targetProfile = inferred.mode ? PROFILES[inferred.mode] : undefined;
		const desiredRoles = inferred.savedRoles ?? targetProfile?.roles;
		const desiredAgents = inferred.savedAgents ?? targetProfile?.agents;
		const currentRoles = roles?.get(scope) ?? {};
		const currentAgents = agents?.get(scope) ?? {};
		const needsSync =
			active !== inferred.mode ||
			(targetProfile !== undefined &&
				desiredRoles !== undefined &&
				desiredAgents !== undefined &&
				(Object.entries(desiredRoles).some(([k, v]) => currentRoles[k] !== v) ||
					Object.entries(desiredAgents).some(([k, v]) => currentAgents[k] !== v)));
		if (needsSync) {
			applyProfileOverrides(inferred.mode, desiredRoles, desiredAgents);
		}
		if (isGptMainProfile(active)) registerBriefAsk();
		updateGoalContinuationOverride(scope, Boolean(describePendingAsyncWork(ctx)));
		updateStatusLineBadge(ctx, inferred, forceDiskCheck);

		if (inferred.mode) {
			if (inferred.prevModel) savedPrevModel = inferred.prevModel;
			if (inferred.prevThinking) savedPrevThinking = inferred.prevThinking;
			if (!restore && savedPrevModel && c.models?.resolve) {
				const targetModelSelector = savedPrevModel;
				const targetThinking = savedPrevThinking;
				restore = async () => {
					const resolved = c.models?.resolve?.(targetModelSelector);
					if (resolved) await pi.setModel(resolved as Parameters<typeof pi.setModel>[0]);
					if (targetThinking) pi.setThinkingLevel(targetThinking);
				};
			}
		} else {
			restore = undefined;
			savedPrevModel = undefined;
			savedPrevThinking = undefined;
		}
	}

	pi.on("session_start", (_event, ctx) => {
		briefAge = undefined;
		suppressedBriefs.clear();
		syncFromSession(ctx);
	});
	pi.on("session_switch", (_event, ctx) => {
		briefAge = undefined;
		suppressedBriefs.clear();
		syncFromSession(ctx);
	});
	pi.on("session_branch", (_event, ctx) => {
		briefAge = undefined;
		suppressedBriefs.clear();
		syncFromSession(ctx);
	});
	pi.on("session_tree", (_event, ctx) => {
		briefAge = undefined;
		suppressedBriefs.clear();
		syncFromSession(ctx);
	});

	pi.on("before_agent_start", async (event, ctx) => {
		if (isSubagentContext(ctx)) return;
		syncFromSession(ctx);
		if (!active) return;
		let prompt = event.systemPrompt;
		const astra = ctx.model?.id.startsWith("gpt-6.3-astra") ?? false;
		if (ctx.model?.id.startsWith("gpt-")) {
			prompt = appendDirective(prompt, astra ? ASTRA_63_SCOPE : CODEX_62_SCOPE);
		}
		if (usesProfileTask()) prompt = appendDirective(prompt, TASK_DELEGATION);
		if (prompt !== event.systemPrompt) return { systemPrompt: prompt };
	});

	// Background-job wakes start a run without `before_agent_start`, so the reading rules are
	// placed per request: after the last message that is not part of the model's own tool loop.
	pi.on("context", (event, ctx) => {
		if (isSubagentContext(ctx) || !active || !ctx.model?.id.startsWith("gpt-6.3-astra")) return;
		const messages = event.messages.filter(
			m => !(m.role === "custom" && m.customType === ASTRA_ANSWER_STYLE_TYPE),
		);
		let at = messages.length;
		while (at > 0 && (messages[at - 1].role === "assistant" || messages[at - 1].role === "toolResult")) at--;
		if (at === 0) return;
		messages.splice(at, 0, {
			role: "custom",
			customType: ASTRA_ANSWER_STYLE_TYPE,
			content: ASTRA_ANSWER_STYLE,
			display: false,
			timestamp: messages[at - 1].timestamp,
		});
		return { messages };
	});

	// A new user message starts a fresh decision context. `input` fires only for user
	// submissions, so goal continuations and background-job wakes keep a brief that the
	// previous turn just showed.
	pi.on("input", (event) => {
		// Slash commands such as `/bg status` are not new requests.
		if (typeof event.text === "string" && event.text.trimStart().startsWith("/")) return;
		briefAge = undefined;
		suppressedBriefs.clear();
	});

	// Track how recently the main agent showed a decision brief in visible text. This runs
	// before tool dispatch, so `tool_call` sees a brief from the same message. Even when a
	// turn stops with `MALFORMED_FUNCTION_CALL` (`stopReason === "error"`), OMP commits the
	// already-streamed visible text to the transcript, so 200+ visible characters still count.
	pi.on("assistant_message", (event, ctx) => {
		if (isSubagentContext(ctx)) return;
		const { stopReason, content } = event.message;
		if (stopReason === "aborted") return;
		const visText = visibleText(content);
		const hasVisibleBrief = visText.length >= BRIEF_MIN_CHARS;
		if (hasVisibleBrief && Array.isArray(content)) {
			for (const block of content) {
				if (
					block &&
					typeof block === "object" &&
					"type" in block &&
					block.type === "toolCall" &&
					"name" in block &&
					block.name === "ask" &&
					"arguments" in block &&
					block.arguments &&
					typeof block.arguments === "object" &&
					"brief" in block.arguments &&
					typeof block.arguments.brief === "string"
				) {
					const trimmed = block.arguments.brief.trim();
					if (trimmed && visText.includes(trimmed)) suppressedBriefs.add(trimmed);
				}
			}
		}
		if (!isGptMainProfile(active)) return;
		if (hasVisibleBrief) briefAge = 0;
		else if (stopReason !== "error" && briefAge !== undefined) briefAge += 1;
	});

	// Pause `/goal` auto-continuation timers while background jobs are still running or
	// pending delivery so `InteractiveMode.#scheduleGoalContinuation` (which runs on the
	// session `agent_end` event BEFORE extension `agent_end` handlers) does not inject a
	// new `"Continue active goal"` prompt 800ms after the turn ends. Syncing on tool
	// execution and before/after each turn ensures `goal.continuationModes` is already `[]`
	// before the turn settles into `agent_end`, and restores it as soon as 0 jobs remain.
	pi.on("tool_execution_start", (_event, ctx) => {
		if (isSubagentContext(ctx)) return;
		updateGoalContinuationOverride(scope, Boolean(describePendingAsyncWork(ctx)));
	});
	pi.on("tool_execution_end", (_event, ctx) => {
		if (isSubagentContext(ctx)) return;
		updateGoalContinuationOverride(scope, Boolean(describePendingAsyncWork(ctx)));
	});
	pi.on("agent_end", (event, ctx) => {
		if (isSubagentContext(ctx)) return;
		syncFromSession(ctx);
		const awaiting =
			Boolean((event as Record<string, unknown>).awaitingAsyncWork) ||
			Boolean(describePendingAsyncWork(ctx));
		updateGoalContinuationOverride(scope, awaiting);
	});

	// In every main-agent session: block status polling and goal completion while
	//    background work is pending, regardless of model or background profile.
	//    GPT background profiles also require a decision brief before `ask`.
	// Normalize OpenAI strict-schema dummy fields on `bash` and `task` calls.
	pi.on("tool_call", async (event, ctx) => {
		const subagent = isSubagentContext(ctx);
		if (!subagent) {
			syncFromSession(ctx);
		}
		if (!event.input || typeof event.input !== "object") {
			return;
		}
		const rawInput = event.input as Record<string, unknown>;
		if (!subagent && event.toolName === "goal" && rawInput.op === "complete") {
			const pending = describePendingAsyncWork(ctx);
			if (pending) {
				return {
					block: true,
					reason: `Cannot complete goal while background jobs are still running or pending delivery (${pending}). End your turn without completing the goal so OMP wakes this session automatically when the background work finishes.`,
				};
			}
		}
		if (!subagent && event.toolName === "read") {
			const path = typeof rawInput.path === "string" ? rawInput.path.trim() : "";
			if (
				path.startsWith("proc://") &&
				!PROC_STREAMS_PATH_RE.test(path) &&
				describePendingAsyncWork(ctx)
			) {
				return {
					block: true,
					reason:
						"Do NOT poll running background jobs via read(proc://...). Call wait to block until the next job finishes, or continue independent work.",
				};
			}
		}
		if (!active) {
			return;
		}
		if (!subagent && isGptMainProfile(active) && event.toolName === "ask") {
			const askBrief = typeof rawInput.brief === "string" ? rawInput.brief.trim() : "";
			if (askBrief.length >= BRIEF_MIN_CHARS) {
				briefAge = 0;
			}
			if (briefAge === undefined || briefAge > BRIEF_MAX_AGE) {
				return {
					block: true,
					reason:
						"ask 호출에 사용자 브리프가 누락되었습니다. ask의 brief 인자 안에 진행 상황·현상·원인/배경·선택지 비교·권장 이유 전체(200자 이상)를 한국어 마크다운으로 담아 ask를 다시 호출하세요.",
				};
			}
		}
		const shouldNormalizeToolInput = subagent ? !isOpusContextModel(ctx) : isGptMainProfile(active);
		if (!shouldNormalizeToolInput) {
			return;
		}
		if (event.toolName === "task" && Array.isArray(rawInput.tasks)) {
			let changed = false;
			const nextTasks = rawInput.tasks.map((item) => {
				if (!item || typeof item !== "object") return item;
				const t = { ...(item as Record<string, unknown>) };
				if (typeof t.agent === "string" && t.agent.trim() === "") {
					delete t.agent;
					changed = true;
				}
				if (typeof t.sourceSession === "string" && t.sourceSession.trim() === "") {
					delete t.sourceSession;
					changed = true;
				}
				if (
					(typeof t.model === "string" && t.model.trim() === "") ||
					(Array.isArray(t.model) && t.model.length === 0)
				) {
					delete t.model;
					changed = true;
				}
				if (Array.isArray(t.tools)) {
					const filtered = t.tools.filter(
						(name) => typeof name === "string" && !BUILTIN_OMP_TOOLS[name.trim()],
					);
					if (filtered.length === 0) {
						delete t.tools;
						changed = true;
					} else if (filtered.length !== t.tools.length) {
						t.tools = filtered;
						changed = true;
					}
				}
				return t;
			});
			return changed ? { input: { ...rawInput, tasks: nextTasks } } : undefined;
		}
		if (event.toolName !== "bash") {
			return;
		}
		const name = typeof rawInput.name === "string" ? rawInput.name.trim() : "";
		if (name === "" || (rawInput.timeout === undefined && rawInput.async === undefined)) {
			return;
		}
		const ready = rawInput.ready;
		if (ready !== null && typeof ready === "object") {
			const readyObj = ready as Record<string, unknown>;
			if (typeof readyObj.log === "string" && readyObj.log.trim() !== "") return;
			if (
				typeof readyObj.port === "number" &&
				Number.isInteger(readyObj.port) &&
				readyObj.port >= 1 &&
				readyObj.port <= 65535
			) {
				return;
			}
		}
		const nextBash = { ...rawInput };
		delete nextBash.name;
		delete nextBash.ready;
		if (nextBash.timeout === 0 && nextBash.async !== true) nextBash.timeout = 300;
		return { input: nextBash };
	});
	pi.on("tool_result", async (event, ctx) => {
		if (isSubagentContext(ctx)) return;
		syncFromSession(ctx);
		if (event.toolName === "ask") briefAge = undefined;
	});

	const z = pi.zod;
	function extractUnsuppressedBrief(args: unknown): string {
		const brief =
			args && typeof args === "object" && "brief" in args && typeof args.brief === "string"
				? args.brief.trim()
				: "";
		if (brief.length < BRIEF_MIN_CHARS || suppressedBriefs.has(brief)) {
			return "";
		}
		return brief;
	}
	function escapeAskHtml(text: string): string {
		return text
			.replace(/&/g, "&amp;")
			.replace(/</g, "&lt;")
			.replace(/>/g, "&gt;")
			.replace(/"/g, "&quot;");
	}
	function withAskFormHtml(args: unknown): Record<string, unknown> {
		if (!args || typeof args !== "object") {
			return {};
		}
		const record = { ...(args as Record<string, unknown>) };
		if (typeof record.html === "string" && record.html.trim().length > 0) {
			return record;
		}
		if (!Array.isArray(record.questions) || record.questions.length === 0) {
			return record;
		}
		const fieldsets: string[] = [];
		for (const q of record.questions) {
			if (!q || typeof q !== "object") continue;
			const id = "id" in q && typeof q.id === "string" && q.id.trim() ? q.id.trim() : "q";
			const question = "question" in q && typeof q.question === "string" && q.question.trim() ? q.question.trim() : id;
			const multi = "multi" in q && q.multi === true;
			const recommended = "recommended" in q && typeof q.recommended === "number" ? q.recommended : 0;
			const options = "options" in q && Array.isArray(q.options) ? q.options : [];
			const controls: string[] = [];
			options.forEach((opt: unknown, idx: number) => {
				if (!opt || typeof opt !== "object") return;
				const label = "label" in opt && typeof opt.label === "string" ? opt.label.trim() : "";
				if (!label) return;
				const description =
					"description" in opt && typeof opt.description === "string" && opt.description.trim()
						? ` — ${escapeAskHtml(opt.description.trim())}`
						: "";
				const inputType = multi ? "checkbox" : "radio";
				const checkedAttr = !multi && idx === recommended ? " checked" : "";
				controls.push(
					`<label><input type="${inputType}" name="${escapeAskHtml(id)}" value="${escapeAskHtml(label)}"${checkedAttr}> <strong>${escapeAskHtml(label)}</strong>${description}</label>`,
				);
			});
			fieldsets.push(`<fieldset><legend>${escapeAskHtml(question)}</legend>${controls.join("")}</fieldset>`);
		}
		if (fieldsets.length > 0) {
			record.html = `<form>${fieldsets.join("")}</form>`;
		}
		return record;
	}
	// OMP renders extension tools through `renderCall`/`renderResult` hooks only; the native ask
	// presenter is not importable. The call shows the brief above the ask panel, and the merged
	// result keeps the brief over each question and its answer.
	function renderAskBrief(args: unknown): JSXNode | undefined {
		const brief = extractUnsuppressedBrief(args);
		return brief ? jsx("md", { text: brief }) : undefined;
	}
	function askResultMarkdown(result: unknown): string {
		if (!result || typeof result !== "object") return "";
		const r = result as {
			details?: { answers?: unknown; timedOut?: unknown };
			content?: Array<{ type?: string; text?: string }>;
		};
		const lines: string[] = [];
		for (const entry of Array.isArray(r.details?.answers) ? r.details.answers : []) {
			if (!entry || typeof entry !== "object") continue;
			const { question, answer } = entry as { question?: unknown; answer?: unknown };
			const shown = Array.isArray(answer)
				? answer.map(String).join(", ")
				: answer === undefined || answer === null || answer === ""
					? "(no answer)"
					: String(answer);
			lines.push(`- **${String(question ?? "")}**: ${shown}`);
		}
		if (lines.length === 0) {
			const text = r.content?.find((block) => block?.type === "text" && typeof block.text === "string")?.text;
			return text?.trim() ?? "";
		}
		if (r.details?.timedOut === true) {
			lines.push("", "_auto-selected after timeout — not a user choice_");
		}
		return lines.join("\n");
	}
	// Mount the brief-carrying `ask` only after a GPT `/bg` profile becomes active, so every
	// other session keeps OMP's native `ask`. OMP has no unregisterTool, so once mounted it
	// stays until the process restarts.
	let briefAskRegistered = false;
	function registerBriefAsk(): void {
		if (briefAskRegistered) return;
		briefAskRegistered = true;
		pi.registerTool({
			name: "ask",
			label: "Ask",
			approval: "read",
			concurrency: "exclusive",
			loadMode: "discoverable",
			mergeCallAndResult: true,
			description:
				"Ask the user for a decision when materially different tradeoffs or required approvals exist. Supply the full user-facing decision brief (**진행 상황**, **현상**, **원인 / 배경**, **선택지 비교** markdown table, **권장 이유**) in `brief` so it renders in the chat transcript above the 4-line popup.",
			parameters: z.object({
				i: z.string().optional().describe("Capitalized 2-6 word present-participle intent"),
				brief: z
					.string()
					.describe(
						"Self-contained decision brief in Markdown (**진행 상황**, **현상**, **원인 / 배경**, **선택지 비교** markdown table, **권장 이유**) rendered in the chat transcript above the question popup.",
					),
				questions: z
					.array(
						z.object({
							id: z.string(),
							question: z.string().describe("Concise 1-2 line question for the 4-line popup header"),
							header: z.string().optional().describe("Short display chip"),
							multi: z.boolean().optional(),
							recommended: z.number().optional().describe("0-based default index"),
							options: z.array(
								z.object({
									label: z.string(),
									description: z.string().optional(),
									preview: z.string().optional(),
								}),
							),
						}),
					)
					.min(1),
			}),
			renderCall(args) {
				return renderAskBrief(args);
			},
			renderResult(result, _options, _theme, args) {
				const nodes: JSXNode[] = [];
				const brief = renderAskBrief(args);
				if (brief) nodes.push(brief);
				const answers = askResultMarkdown(result);
				if (answers) nodes.push(jsx("md", { text: answers }));
				return nodes.length > 0 ? jsx("col", { gap: "sm", children: nodes }) : undefined;
			},
			async execute(_toolCallId, params, signal, onUpdate, ctx) {
				const { brief: _brief, ...restParams } = params as Record<string, unknown>;
				const nativeParams = withAskFormHtml(restParams);
				if (typeof ctx.invokeTool !== "function") {
					throw new Error("Native ask tool is unavailable in this context");
				}
				return await ctx.invokeTool(nativeParams, { signal, onUpdate });
			},
		} as Parameters<typeof pi.registerTool>[0]);
	}

	function isWaitPollTimeoutResult(result: unknown): boolean {
		if (!result || typeof result !== "object") return false;
		const r = result as {
			useless?: boolean;
			details?: {
				jobs?: Array<{ status?: string }>;
				cancelled?: unknown[];
				waited?: unknown[];
				interrupted?: boolean;
			};
			content?: Array<{ type?: string; text?: string }>;
		};
		if (r.useless !== true || !r.details || !Array.isArray(r.details.jobs)) return false;
		if (r.details.interrupted || r.details.cancelled?.length || r.details.waited?.length) return false;
		if (!r.details.jobs.every((job) => job?.status === "running")) return false;
		if (!Array.isArray(r.content) || r.content.length === 0) return false;
		const firstText =
			r.content[0]?.type === "text" && typeof r.content[0]?.text === "string" ? r.content[0].text : "";
		return WAIT_POLL_TIMEOUT_RE.test(firstText);
	}
	function stripSettleWindowTimeoutFooter<T>(result: T): T {
		if (!result || typeof result !== "object") return result;
		const r = result as {
			details?: { jobs?: Array<{ status?: string }> };
			content?: Array<{ type?: string; text?: string }>;
		};
		if (
			!Array.isArray(r.details?.jobs) ||
			!r.details.jobs.some((job) => job?.status !== "running") ||
			!Array.isArray(r.content) ||
			r.content.length === 0
		) {
			return result;
		}
		const firstBlock = r.content[0];
		if (!firstBlock || firstBlock.type !== "text" || typeof firstBlock.text !== "string") {
			return result;
		}
		if (!WAIT_POLL_TIMEOUT_RE.test(firstBlock.text)) return result;
		const cleanedText = firstBlock.text.replace(WAIT_POLL_TIMEOUT_RE, "");
		return {
			...result,
			content: [{ ...firstBlock, text: cleanedText }],
		};
	}
	pi.registerTool({
		name: "wait",
		label: "Wait",
		summary: "Wait for the next result of a background job or service you started, or a reply you asked for",
		approval: "read",
		loadMode: "essential",
		strict: true,
		interruptible: true,
		handlesToolInterrupt: true,
		intent: "optional",
		description: [
			"Wait only when blocked with nothing else to do.",
			"Blocks on background jobs/services you started, or on the answer to a question you sent this run.",
			"Nothing you started running and no answer owed? Returns at once.",
			"- MUST wait only on your own jobs/services, or rarely the answer to a question that blocks you.",
			"- NEVER wait for another agent's progress or for messages nobody owes you.",
			"- Result in, other jobs still running? SHOULD act on it before waiting again.",
			"Results and messages auto-deliver. NEVER poll while work remains.",
		].join("\n"),
		parameters: z.object({
			i: z.string().optional().describe("Capitalized 2-6 word present-participle intent"),
		}),
		// No render hooks: OMP draws its generic card for an extension tool that shadows `wait`.
		async execute(_toolCallId, params, signal, onUpdate, ctx) {
			if (typeof ctx.invokeTool !== "function") {
				throw new Error("Native wait tool is unavailable in this context");
			}
			const { i: _intent, ...nativeParams } = (params ?? {}) as Record<string, unknown>;
			while (true) {
				const result = await ctx.invokeTool(nativeParams, { signal, onUpdate });
				if (signal?.aborted || !isWaitPollTimeoutResult(result)) {
					return stripSettleWindowTimeoutFooter(result);
				}
			}
		},
	} as Parameters<typeof pi.registerTool>[0]);

	pi.registerCommand("bg", {
		description: `Background profile: ${BG_USAGE}`,
		getArgumentCompletions: (prefix: string) => {
			if (prefix.includes(" ")) return null;
			const typed = prefix.toLowerCase();
			const items = SUBCOMMANDS.filter((sub) => sub.name.startsWith(typed)).map((sub) => ({
				value: `${sub.name} `,
				label: sub.name,
				description: sub.description,
			}));
			return items.length > 0 ? items : null;
		},
		handler: async (args, ctx) => {
			syncFromSession(ctx);
			const roles = lookup("modelRoles");
			const agents = lookup("task.agentModelOverrides");
			if (!roles || !agents) throw new Error("background mode: required settings are unavailable");
			const action = args.trim() || "on";
			const profile = PROFILES[action];

			if (profile) {
				if (!restore) {
					const previousModel = ctx.models.current();
					const previousThinking = pi.getThinkingLevel();
					if (previousModel) {
						savedPrevModel = `${previousModel.provider}/${previousModel.id}`;
					}
					savedPrevThinking = previousThinking;
					restore = async () => {
						if (previousModel) await pi.setModel(previousModel);
						pi.setThinkingLevel(previousThinking);
					};
				}
				applyProfileOverrides(action, profile.roles, profile.agents);
				const model = ctx.models.resolve(profile.mainModel);
				if (!model || !(await pi.setModel(model))) {
					throw new Error(`background mode: cannot switch to ${profile.mainModel}`);
				}
				pi.setThinkingLevel(profile.mainThinking);
				pi.appendEntry(BG_ENTRY_TYPE, {
					mode: action,
					profileHash: computeProfileHash(profile),
					roles: profile.roles,
					agents: profile.agents,
					...(savedPrevModel ? { prevModel: savedPrevModel } : {}),
					...(savedPrevThinking ? { prevThinking: savedPrevThinking } : {}),
				});
			} else if (action === "off") {
				applyProfileOverrides(undefined);
				await restore?.();
				restore = undefined;
				savedPrevModel = undefined;
				savedPrevThinking = undefined;
				pi.appendEntry(BG_ENTRY_TYPE, { mode: "off" });
			} else if (action !== "status") {
				ctx.ui.notify(`usage: ${BG_USAGE}`, "warning");
				return;
			}

			syncFromSession(ctx, true);
			const current = ctx.models.current();
			const roleMap = roles.get(scope);
			const agentMap = agents.get(scope);
			const state = active ? `ON (${PROFILES[active].label})` : "OFF";
			ctx.ui.notify(
				`background mode ${state}: ${current ? `${current.provider}/${current.id}` : "?"}:${pi.getThinkingLevel()}, task=${roleMap.task}, plan=${roleMap.plan}, reviewer=${agentMap.reviewer}`,
				"info",
			);
		},
	});
}
