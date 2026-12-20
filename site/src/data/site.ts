// Assumptions:
// - Production URL is a stand-in (https://dynocap.dev) until a host is chosen. placeholder: true.
// - Homebrew installs baires/tap/dynocap from github.com/baires/homebrew-tap.
// - /install.sh serves scripts/install.sh. The curl command uses the production domain.
// - Source build remains ./scripts/build-macos.sh from a checkout.
// - @dynocap/sdk and @dynocap/mcp ship in this repository. Release CI publishes matching versions to npm.
// - Timings are medians from docs/research/boot-time.md, one Apple Silicon Mac, 13 Nov 2026.
//   They apply after the daemon is up and the guest image or runtime is already prepared.

export const site = {
  name: "DynoCap",
  role: "Local Linux VMs",
  url: "https://dynocap.dev",
  placeholder: true,
  description:
    "Local Linux sandboxes for coding agents on macOS. Start a task with the CLI, SDK, or MCP. Edit in VS Code and review the patch before applying it.",
  repository: "https://github.com/baires/dynocap",
  license: "Apache-2.0",
  licenseHref: "https://www.apache.org/licenses/LICENSE-2.0",
};

export const hero = {
  title: "Give your coding agent its own Linux machine.",
  lede: "A fresh microVM for every task, ready in 299 ms, with no network and no host folders mounted. Review the patch before anything touches your checkout.",
};

export const worktreeComparison = {
  path: "/dynocap-vs-git-worktrees",
  title: "DynoCap vs. Git Worktrees",
  description:
    "Compare Git worktrees and DynoCap for AI coding agents. Learn when to use a separate checkout, when to run code in a Linux sandbox, and how to use both.",
};

export const workflow = [
  {
    title: "Copy your project",
    command: "dynocap clone . demo",
    text: "Imports the current directory into a disposable workspace.",
  },
  {
    title: "Run code inside",
    command: "dynocap exec demo -- uname -a",
    text: "Runs in the Linux guest. Output returns to your terminal.",
  },
  {
    title: "Review the changes",
    command: "dynocap diff demo",
    text: "Shows the patch for anything you or your agent changed.",
  },
  {
    title: "Export and clean up",
    command: "dynocap finish demo",
    text: "Saves the patch and logs, then destroys the sandbox.",
  },
];

// The commands in site/demo/workflow.tape, in order. Keep the two in sync.
export const demo = {
  video: "/demo/dynocap-workflow",
  duration: "20-second",
  commands: [
    "cat README.md",
    "dynocap clone . demo",
    "dynocap exec demo -- uname -sr",
    "dynocap exec demo -- sed -i 's/from the host/from a microVM/' README.md",
    "dynocap diff demo",
    "dynocap finish demo",
    "cat README.md",
  ],
};

// baseline -> fork (per candidate, concurrent) -> compare -> export. The multi-candidate
// extension of the single-task workflow above, same shape, same four-step lifecycle.
export const compare = [
  {
    title: "Freeze a baseline",
    command: "dynocap baseline eval.json",
    text: "Captures the project once, from a manifest listing the check and every candidate patch.",
  },
  {
    title: "Fork each candidate",
    command: "dynocap fork $id patch-a patch-b patch-c",
    text: "Runs the same check against each patch, in its own guest, at the same time.",
  },
  {
    title: "Compare outcomes",
    command: "dynocap compare patch-a patch-b patch-c",
    text: "Reports what happened to each: passed, failed the check, or did not apply.",
  },
];

export const candidateOutcomes = [
  {
    name: "patch-a",
    outcome: "passed",
    detail: "Applied. Check found the expected value.",
  },
  {
    name: "patch-b",
    outcome: "check_failed",
    detail: "Applied. Check found the wrong value.",
  },
  {
    name: "patch-c",
    outcome: "patch_rejected",
    detail: "Expected a different starting line.",
  },
];

export const installation = {
  brew: "brew install baires/tap/dynocap",
  curl: "curl -fsSL https://dynocap.dev/install.sh | sh",
  source: './scripts/build-macos.sh\nexport PATH="$PWD/.build/release:$PATH"',
  skill: "npx skills add baires/dynocap",
  placeholder: false,
};

export const setup = [
  {
    title: "Install DynoCap",
    text: "Homebrew installs the CLI and its companions.",
    command: installation.brew,
  },
  {
    title: "Prepare your project",
    text: "Doctor builds the guest image and prepares the detected runtime.",
    command: "cd ~/code/my-app\ndynocap doctor --fix",
  },
];

// `at` places each median on a 0 to 1000 ms scale.
export const measurements = [
  {
    value: "11",
    unit: "ms",
    at: 1.1,
    label: "Next command in a running microVM",
    command: "dynocap exec",
    sample: "Median, after run returned",
  },
  {
    value: "299",
    unit: "ms",
    at: 29.9,
    label: "Fresh microVM, ready for commands",
    command: "dynocap run",
    sample: "Median of 6 runs",
  },
  {
    value: "491",
    unit: "ms",
    at: 49.1,
    label: "Small project copied in and ready",
    command: "dynocap clone",
    sample: "One-file directory, shell:1, 3 runs",
  },
  {
    value: "989",
    unit: "ms",
    at: 98.9,
    label: "This repository copied in and ready",
    command: "dynocap clone",
    sample: "387 files, shell:1, 2 runs",
  },
];

export const editor = {
  guide: "/docs/how-to/edit-in-vscode",
  actions: [
    {
      label: "Open the running task named demo",
      command: "dynocap code --attach demo",
    },
    {
      label: "Start fresh from the current directory",
      command: "dynocap code .",
    },
  ],
};

export const doors = [
  {
    title: "Your terminal",
    command: "Read the CLI reference",
    text: "Use clone, exec, shell, diff, and finish. Keep your editor and the terminal you already use.",
    href: "/docs/reference/cli/commands",
  },
  {
    title: "Your application",
    command: "Use the TypeScript SDK",
    text: "Create tasks, execute commands, and collect results from your own agent loop through the local daemon.",
    href: "/docs/how-to/integrate-typescript-sdk",
  },
];

export const boundary = [
  {
    host: "Your checkout",
    guest:
      "A copy in a disposable workspace. Your directory is never mounted into the guest.",
  },
  {
    host: "Your network",
    guest:
      "No network device at all, unless you choose filtered registry access or NAT for that task.",
  },
  {
    host: "Your kernel",
    guest:
      "A separate Linux kernel under Apple’s Virtualization framework, not a container sharing yours.",
  },
  {
    host: "Your decision",
    guest:
      "finish exports a patch and logs, then destroys the microVM. Nothing is applied until you apply it.",
  },
];

export const controls = [
  {
    flag: "--runtime node:24",
    title: "Toolchain",
    text: "Detected from your project, attached read-only.",
  },
  {
    flag: "--cpus 4 --memory 4096",
    title: "Resources",
    text: "Sized per task, from a quick check to a heavy build.",
  },
  {
    flag: "--network filtered",
    title: "Network",
    text: "Off by default. Filtered or NAT when a task needs it.",
  },
  {
    flag: "--ttl 900",
    title: "Lifetime",
    text: "30 seconds to 24 hours. Nothing lingers.",
  },
];

export const runtimes = [
  { name: "node", version: "24" },
  { name: "node", version: "22" },
  { name: "python", version: "3.14" },
  { name: "go", version: "1.27" },
  { name: "shell", version: "1" },
];

export const nav = [
  { href: "/#speed", label: "Speed" },
  { href: "/#isolation", label: "Isolation" },
  { href: "/#vscode", label: "VS Code" },
  { href: "/#compare", label: "Compare" },
  { href: "/#agents", label: "Agents" },
  { href: "/#install", label: "Get started" },
  { href: "/docs", label: "Docs" },
  { href: site.repository, label: "GitHub" },
];

export const guides = [
  {
    title: "Boot a guest",
    text: "Check the Mac, build the CLI, and run one command in a Linux guest.",
    href: "/docs/tutorials/getting-started",
  },
  {
    title: "Run a project task",
    text: "Clone a repo into a sandbox, exec, look at the diff, then finish and keep the patch.",
    href: "/docs/tutorials/agent-task-workflow",
  },
  {
    title: "Edit in VS Code",
    text: "Start a sandbox or pick up an agent’s task. Save edits in Linux and export a patch.",
    href: editor.guide,
  },
  {
    title: "Call it from TypeScript",
    text: "Start a task from @dynocap/sdk, exec in the workspace, and collect the result.",
    href: "/docs/how-to/integrate-typescript-sdk",
  },
  {
    title: "Hand it to an agent",
    text: "Connect Claude Code, OpenAI Codex, or Gemini CLI to your project.",
    href: "/docs/how-to/configure-mcp-server",
  },
];

export const quadrants = [
  {
    id: "tutorials",
    title: "Tutorials",
    text: "Build the CLI, then run a full task.",
  },
  {
    id: "how-to",
    title: "How-to guides",
    text: "VS Code, shells, dependencies, networking, the SDK, MCP, and doctor.",
  },
  {
    id: "reference",
    title: "Reference",
    text: "CLI contracts, JSON, the SDK, MCP tools, and the guest protocol.",
  },
  {
    id: "explanation",
    title: "Explanation",
    text: "The daemon, the isolation boundary, TTL, and how patches are made.",
  },
];
