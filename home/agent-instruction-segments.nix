let
  allHarnesses = [
    "omp"
    "claude"
    "codex"
    "agy"
  ];
  segment = source: class: harnesses: order: {
    inherit
      class
      harnesses
      order
      source
      ;
  };
in
{
  core = segment ./files/agent-instructions/segments/core.md "context" allHarnesses 100;
  runbear = segment ./files/agent-instructions/segments/runbear.md "context" allHarnesses 200;
  two-factor-codes =
    segment ./files/agent-instructions/segments/two-factor-codes.md "context" allHarnesses
      300;
  claude-tools = segment ./files/agent-instructions/segments/claude-tools.md "context" [
    "claude"
  ] 900;
  codex-tools = segment ./files/agent-instructions/segments/codex-tools.md "context" [ "codex" ] 900;
  omp-tools = segment ./files/agent-instructions/segments/omp-tools.md "context" [ "omp" ] 900;
  agy-tools = segment ./files/agent-instructions/segments/agy-tools.md "context" [ "agy" ] 900;

  guardrails =
    segment ./files/agent-instructions/segments/guardrails.md "persistent" allHarnesses
      100;
  implementation-discipline =
    segment ./files/agent-instructions/segments/implementation-discipline.md "persistent" allHarnesses
      200;

  destructive-operations =
    (segment ./files/agent-instructions/segments/destructive-operations.md "onDemand" allHarnesses 100)
    // {
      description = "Apply before deleting data, overwriting unrelated work, or running destructive operations.";
    };
  public-api =
    (segment ./files/agent-instructions/segments/public-api.md "onDemand" allHarnesses 200)
    // {
      description = "Apply before changing a public or exported API.";
    };
  verification =
    (segment ./files/agent-instructions/segments/verification.md "onDemand" allHarnesses 300)
    // {
      description = "Apply when reporting that implementation work is complete or verified.";
    };
  pull-request-creation =
    (segment ./files/agent-instructions/segments/pull-request-creation.md "onDemand" allHarnesses 400)
    // {
      description = "Apply when preparing and creating a GitHub pull request.";
    };
  pull-request-review-handling =
    (segment ./files/agent-instructions/segments/pull-request-review-handling.md "onDemand" allHarnesses
      500
    )
    // {
      description = "Apply when collecting, handling, and responding to GitHub pull request review feedback.";
    };
  pull-request-merge =
    (segment ./files/agent-instructions/segments/pull-request-merge.md "onDemand" allHarnesses 600)
    // {
      description = "Apply when preparing to merge a GitHub pull request.";
    };

  task-intent-boundary =
    (segment ./files/agent-instructions/segments/task-intent-boundary.md "critical" [
      "omp"
      "agy"
    ] 100)
    // {
      description = "Prevent the agent from turning analysis, investigation, review, reporting, confirmation, or dry-run requests into unauthorized implementation.";
    };
  application-code-change-approval =
    (segment ./files/agent-instructions/segments/application-code-change-approval.md "critical"
      allHarnesses
      150
    )
    // {
      description = "Require explicit user approval before modifying application runtime code, product behavior, or business logic.";
    };
  runbear-slack-automation =
    (segment ./files/agent-instructions/segments/runbear-slack-automation.md "critical" allHarnesses
      200
    )
    // {
      description = "Require the isacbear Slack user token and user approval for Slack mutations outside approved test conversations.";
    };
  slack-message-completeness =
    (segment ./files/agent-instructions/segments/slack-message-completeness.md "critical" allHarnesses
      250
    )
    // {
      description = "Read every attachment, image, file, and block of a Slack message before replying to, summarizing, or acting on it.";
    };
  temporary-resource-cleanup =
    (segment ./files/agent-instructions/segments/temporary-resource-cleanup.md "critical" allHarnesses
      300
    )
    // {
      description = "Record every temporary resource in a per-session append-only JSONL cleanup-resource ledger under ~/.cache/cleanup-ledgers, link child and takeover ledgers, sweep for unrecorded candidates before reporting, and delete only proven-owned resources after the user declares the task finished or requests cleanup.";
    };

  pull-request-creation-approval =
    (segment ./files/agent-instructions/segments/pull-request-creation-approval.md "critical"
      allHarnesses
      400
    )
    // {
      description = "Block pull request creation unless mandatory reviewer, assignee, and approval conditions are satisfied.";
    };
  pull-request-review-guard =
    (segment ./files/agent-instructions/segments/pull-request-review-guard.md "critical" allHarnesses
      500
    )
    // {
      description = "Require current-head runbear-bot review for runbear-io pull requests and preserve review authority and pending-state guards.";
    };
  pull-request-merge-authorization =
    (segment ./files/agent-instructions/segments/pull-request-merge-authorization.md "critical"
      allHarnesses
      600
    )
    // {
      description = "Preserve standing merge authorization and block unauthorized pull request merging.";
    };
  release-gate =
    (segment ./files/agent-instructions/segments/release-gate.md "critical" allHarnesses 700)
    // {
      description = "Block tagging or publishing a release until every change since the latest release tag is reviewed and no regression or new bug remains.";
    };
  korean-only-opus =
    (segment ./files/agent-instructions/segments/korean-only-opus.md "critical" [
      "omp"
      "claude"
    ] 800)
    // {
      description = "On Claude Opus 5.5 only, write every user-facing message in Korean regardless of the language of system, tool, or agent messages.";
    };

  response-style = segment ./files/agent-instructions/segments/response-style.md "personality" [
    "omp"
    "agy"
  ] 100;
}
