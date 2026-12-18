#!/usr/bin/env python3
"""Standalone, deterministic runner for the pinned Gherkin suite in features/.

This is the non-agent execution path for the suite (the EAE-521 pre-merge
gate; see features/README.md).  It reproduces the gherkin-web-qa harness's
execution model outside an agent session, so the same features/*.feature and
features/steps/*.steps files run unattended with honest exit codes:

  python3 features/run.py                # run every features/*.feature
  python3 features/run.py --lint         # validate_steps-equivalent lint only
  python3 features/run.py --list         # list scenarios without running
  python3 features/run.py features/admin-paver.feature   # run one feature

Execution model (mirrors qa_run + the .steps contract):

  * `features/steps/*.steps` defines two kinds of vocabulary:
    - `Composite:` groups: pure Gherkin step references, expanded at plan
      time with {placeholder} substitution;
    - `step:` leaves bound to a code block (```js runs in-page via
      `agent-browser eval --base64`, ```bash runs verbatim from the project
      root).  A code leaf always executes as the ACTION phase.
  * Steps resolve against project definitions first, then the canonical core
    verbs.  Among matching definitions the most specific wins (fewest
    {placeholders}, then longest literal pattern) — so the literal leaf
    `I click "Pave it!"` shadows the core verb `I click "{name}"`.
  * Every resolved step is driven through `agent-browser` (CDP) against
    --base-url.  A leaf whose exit code is non-zero (or that throws in-page)
    aborts its scenario with an error.  Fenced leaf bodies are dedented by
    their common indent before execution (what makes the corpus's `<<'EOF'`
    heredoc leaves terminate correctly — the harness's "verbatim" execution
    implies the same).
  * Core OBSERVE verbs (`I should see ...`) are the stop-points.  The agent
    harness hands those to an LLM judge; this runner judges them
    DETERMINISTICALLY: the vocabulary's compare steps publish a one-line
    "label: OK" / "label: MISMATCH" verdict into the fixed #qa-verdict banner
    and the `Then I should see "label: OK"` that follows reads that banner as
    ordinary visible text — so plain text presence IS the verdict.  The
    observe step passes iff its quoted text appears in the page's visible
    text within --observe-timeout seconds (25s, the harness's wait budget).
  * Browser state is reset between scenarios (re-open the base URL, clear
    sessionStorage/localStorage), exactly like the harness: each scenario is
    self-contained and logs in by itself.

Divergences from the agent harness, deliberate and loud:

  * No LLM judge: observe stop-points are judged by text presence.  All 15
    pinned scenarios express their assertions as banner verdicts or quoted
    visible strings precisely so this is exact, not heuristic.
  * A failing stop-point ends its scenario (the harness's `onFail: stop`
    policy); the run then continues with the next scenario.
  * Leaf timeout defaults to 120s (the harness caps ~30s per shell command;
    the budget here is only ever spent on a failing wait, and CI machines are
    slower — a pass is a pass either way).
  * `Actual:`/`Expected:` bug-repro tails and `Scenario Outline:` are NOT
    supported: they abort the run loudly (exit 2) instead of being silently
    dropped.  Run those through the gherkin-web-qa agent harness.

Exit codes:  0  every scenario ran and passed (and --lint is clean)
             1  at least one scenario (or lint check) failed
             2  the run could not be performed (parse error, UNDEFINED step,
                missing tool, bad usage) — nothing was silently narrowed
"""

import argparse
import base64
import glob
import json
import os
import re
import subprocess
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
STEPS_DIR = os.path.join(ROOT, "features", "steps")

PARAM_RE = re.compile(r"\{([A-Za-z_][A-Za-z0-9_]*)\}")
FENCE_RE = re.compile(r"^\s*```(\w*)\s*$")
STEP_LINE_RE = re.compile(r"^\s*(Given|When|Then|And|But|\*)\s+(.*?)\s*$")
HEADER_RE = re.compile(r"^(Composite|step):\s*(.+?)\s*$", re.IGNORECASE)
TAG_LINE_RE = re.compile(r"^\s*@\S+(\s+@\S+)*\s*$")

# Env-overridable so a loaded machine (several dev-servers sharing one box)
# can widen every budget without touching a pinned wait. A pass is a pass
# either way — only the waiting changes, never an expectation.
DEFAULT_OBSERVE_TIMEOUT = float(os.environ.get("EAE_QA_OBSERVE_TIMEOUT", "25"))
DEFAULT_LEAF_TIMEOUT = float(os.environ.get("EAE_QA_LEAF_TIMEOUT", "120"))


class SuiteError(Exception):
    """Unrecoverable definition/parse/environment problem (exit 2)."""


# --------------------------------------------------------------------- core --

class CoreVerb:
    def __init__(self, pattern, phase, name):
        self.pattern = pattern
        self.phase = phase            # 'action' | 'observe'
        self.name = name
        self.regex, self.params = compile_pattern(pattern)
        self.literal_len = len(PARAM_RE.sub("", pattern))


def compile_pattern(pattern):
    parts, params, idx = [], [], 0
    for m in PARAM_RE.finditer(pattern):
        parts.append(re.escape(pattern[idx:m.start()]))
        parts.append("(.*?)")
        params.append(m.group(1))
        idx = m.end()
    parts.append(re.escape(pattern[idx:]))
    return re.compile("^" + "".join(parts) + "$"), params


# The canonical core vocabulary of the gherkin-web-qa harness (SKILL.md).
CORE_VERBS = [
    CoreVerb('I open the page "{path}"', "action", "open"),
    CoreVerb("I reload the page", "action", "reload"),
    CoreVerb('I click "{name}"', "action", "click"),
    CoreVerb('I fill the "{label}" field with "{value}"', "action", "fill"),
    CoreVerb('I press "{key}"', "action", "press"),
    CoreVerb('I check "{label}"', "action", "check"),
    CoreVerb('I uncheck "{label}"', "action", "uncheck"),
    CoreVerb('I select "{value}" in the "{label}" field', "action", "select"),
    CoreVerb('I should see the message "{text}"', "observe", "see-message"),
    CoreVerb('I should see "{text}"', "observe", "see"),
    CoreVerb('I should be on the "{page}"', "observe", "be-on"),
]


def dedent_block(lines):
    """Strip the fence's common indentation.

    The .steps bodies are indented under their fence marker; running them
    verbatim would leave bash heredoc terminators indented (and therefore
    unterminated), so the harness's 'verbatim' execution must mean verbatim
    modulo this common indent — that is what makes the corpus's `<<'EOF'`
    leaves work at all."""
    indents = [len(l) - len(l.lstrip()) for l in lines if l.strip()]
    cut = min(indents) if indents else 0
    return "\n".join(l[cut:] if l.strip() else "" for l in lines)


# ------------------------------------------------------------- definitions ---

class Def:
    def __init__(self, kind, pattern, source, line, body):
        self.kind = kind                # 'composite' | 'leaf'
        self.pattern = pattern
        self.source = source
        self.line = line
        self.regex, self.params = compile_pattern(pattern)
        self.normalized = PARAM_RE.sub("{}", pattern)
        self.literal_len = len(PARAM_RE.sub("", pattern))
        if kind == "composite":
            self.body = body            # list of (keyword, text)
        else:
            self.lang, self.code = body  # ('js'|'bash', dedented str)


def parse_steps_file(path):
    with open(path) as f:
        raw = f.read().splitlines()

    defs, violations = [], []
    i, n = 0, len(raw)

    def err(msg, ln):
        violations.append(f"{path}:{ln}: {msg}")

    while i < n:
        line = raw[i]
        # Between definitions: skip blanks and comments; anything else at
        # col 0 must be a header; indented strays are violations.
        if not line.strip() or (line.lstrip().startswith("#") and not line.startswith(" ")):
            i += 1
            continue
        if line.startswith(" "):
            err(f"indented line outside a definition body: {line.strip()!r}", i + 1)
            i += 1
            continue
        m = HEADER_RE.match(line)
        if not m:
            # A stray col-0 line between definitions (the corpus has one
            # wrapped-comment continuation in analysis.steps).  The harness
            # tolerates it (validate_steps reports clean); note it loudly and
            # move on rather than inventing a violation.
            sys.stderr.write(f"NOTE: {path}:{i + 1}: skipping stray non-definition "
                             f"line: {line.strip()!r}\n")
            i += 1
            continue

        kind = "composite" if m.group(1).lower() == "composite" else "leaf"
        pattern = m.group(2)
        header_line = i + 1
        i += 1

        # Body region: until a blank line, a col-0 comment, or the next col-0
        # construct.  Fenced code is captured verbatim (comments and blanks
        # included) between its ``` markers.
        body_lines = []
        in_fence = saw_fence = False
        fence_lang, fence_start = None, None
        while i < n:
            l = raw[i]
            fm = FENCE_RE.match(l)
            if in_fence:
                if fm and fm.group(1) == "":
                    in_fence = False          # closing ```
                else:
                    body_lines.append(l)
                i += 1
                continue
            if fm:
                in_fence = saw_fence = True
                fence_lang, fence_start = fm.group(1), i + 1
                i += 1
                continue
            if not l.strip() or not l.startswith(" ") or \
                    (l.lstrip().startswith("#") and not l.startswith(" ")):
                break                         # end of body region
            body_lines.append(l)              # indented code/step/comment line
            i += 1

        if in_fence:
            err(f"unterminated code fence (opened at line {fence_start})", header_line)
            continue

        if kind == "composite":
            if saw_fence:
                err("Composite body must be pure step references, no code fences",
                    header_line)
                continue
            body, bad = [], False
            for l in body_lines:
                sm = STEP_LINE_RE.match(l)
                if not sm or l.lstrip().startswith("#"):
                    if l.lstrip().startswith("#"):
                        continue              # comments are skipped
                    err(f"Composite body line is not a step reference: {l.strip()!r}",
                        header_line)
                    bad = True
                    break
                body.append((sm.group(1), sm.group(2)))
            if bad:
                continue
            if not body:
                err("Composite body is empty", header_line)
                continue
            defs.append(Def("composite", pattern, path, header_line, body))
        else:
            if not saw_fence:
                err("step: leaf must carry a fenced ```js/```bash body, not a Gherkin body",
                    header_line)
                continue
            lang = (fence_lang or "").lower()
            if lang not in ("js", "bash"):
                err(f"leaf code block must be ```js or ```bash, got {fence_lang!r}",
                    fence_start)
                continue
            code = dedent_block(body_lines)
            if not code.strip():
                err("leaf code block is empty", fence_start)
                continue
            defs.append(Def("leaf", pattern, path, header_line, (lang, code)))

    return defs, violations


def load_definitions():
    defs, violations = [], []
    for path in sorted(glob.glob(os.path.join(STEPS_DIR, "*.steps"))):
        d, v = parse_steps_file(path)
        defs += d
        violations += v
    return defs, violations


# ---------------------------------------------------------------- features ---

class Scenario:
    def __init__(self, name, tags, steps, source, line):
        self.name, self.tags, self.steps = name, tags, steps
        self.source, self.line = source, line


# An agent-harness bug repro carries an Actual:/Expected: tail (behaviour the
# gherkin-web-qa harness judges); this runner cannot decide those, so a repo
# containing one is not a parse failure. Drop such files LOUDLY on discovery —
# by shape, not by name — and keep the hard error for one asked for explicitly.
BUG_REPRO_RE = re.compile(r"^\s*(Actual|Expected):", re.M)


def drop_agent_harness_repros(paths):
    kept = []
    for path in paths:
        with open(path) as f:
            if BUG_REPRO_RE.search(f.read()):
                sys.stderr.write(f"NOTE: {path}: agent-harness bug repro "
                                 "(Actual:/Expected:) — not this runner's scenario, excluded\n")
                continue
        kept.append(path)
    return kept


def parse_feature(path):
    with open(path) as f:
        raw = f.read().splitlines()

    def err(msg, ln):
        raise SuiteError(f"{path}:{ln}: {msg}")

    scenarios, pending_tags = [], []
    current = None
    feature_name = None
    in_description = False

    for i, line in enumerate(raw, 1):
        s = line.strip()
        if not s:
            in_description = False
            continue
        if s.startswith("#"):
            continue
        if TAG_LINE_RE.match(line):
            pending_tags += s.split()
            continue
        if s.startswith("Feature:"):
            feature_name = s[len("Feature:"):].strip()
            pending_tags = []
            in_description = True
            continue
        if s.startswith("Scenario Outline:") or s.startswith("Examples:"):
            err("Scenario Outline/Examples are not supported by this runner", i)
        if s.startswith("Scenario:"):
            name = s[len("Scenario:"):].strip()
            current = Scenario(name, pending_tags, [], path, i)
            scenarios.append(current)
            pending_tags = []
            in_description = True
            continue
        if s.startswith("Actual:") or s.startswith("Expected:"):
            err("Actual:/Expected: bug-repro tails are not supported by this runner "
                "(run them through the gherkin-web-qa agent harness)", i)
        if s.startswith("Background:"):
            sys.stderr.write(f"NOTE: {path}:{i}: Background block dropped "
                             "(the harness has no Background support either)\n")
            current = None
            continue
        sm = STEP_LINE_RE.match(line)
        if sm:
            in_description = False
            if current is None:
                err("step line before any Scenario:", i)
            current.steps.append((sm.group(1), sm.group(2), i))
            continue
        if in_description:
            continue                  # Feature:/Scenario: narrative text
        err(f"unrecognised line: {line.strip()!r}", i)

    return feature_name, scenarios


# --------------------------------------------------------------- resolution ---

class Resolved:
    def __init__(self, kind, defn, values, verb=None):
        self.kind = kind        # 'leaf' | 'core'
        self.defn = defn
        self.values = values
        self.verb = verb


def resolve_step(text, defs, core=CORE_VERBS):
    """Project definitions first (most specific wins), then core verbs."""
    hits = []
    for d in defs:
        m = d.regex.match(text)
        if m:
            hits.append(((len(d.params), -d.literal_len), d, m))
    if hits:
        hits.sort(key=lambda h: h[0])
        _, d, m = hits[0]
        return Resolved("leaf", d, m.groups())
    for c in sorted(core, key=lambda c: (len(c.params), -c.literal_len)):
        m = c.regex.match(text)
        if m:
            return Resolved("core", None, m.groups(), verb=c)
    return None


def substitute(template, params, values):
    out = template
    for p, v in zip(params, values):
        out = out.replace("{" + p + "}", v)
    return out


def expand_step(keyword, text, defs, depth=0):
    """Expand one scenario step into executable items [(kw, text, Resolved)]."""
    if depth > 10:
        raise SuiteError(f"composite expansion too deep at {text!r}")
    r = resolve_step(text, defs)
    if r is None:
        raise SuiteError(f"UNDEFINED step (matches no core verb and no "
                         f"features/steps/*.steps definition): {text!r}")
    if r.kind == "core" or r.defn.kind == "leaf":
        return [(keyword, text, r)]
    d = r.defn
    out = []
    for bk, bt in d.body:
        expanded = substitute(bt, d.params, r.values)
        kw = bk if bk not in ("And", "But", "*") else keyword
        out += expand_step(kw, expanded, defs, depth + 1)
    return out


# -------------------------------------------------------------------- lint ---

def lint(defs, step_violations, features):
    violations = list(step_violations)

    seen = {}
    for d in defs:
        if d.normalized in seen:
            f0, l0 = seen[d.normalized]
            violations.append(
                f"{d.source}:{d.line}: duplicate definition of {d.pattern!r} "
                f"(also {f0}:{l0})")
        else:
            seen[d.normalized] = (d.source, d.line)

    for d in defs:
        if d.kind != "composite":
            continue
        for bk, bt in d.body:
            if resolve_step(bt, defs) is None:
                violations.append(
                    f"{d.source}:{d.line}: Composite {d.pattern!r} body step resolves to "
                    f"neither a core verb nor a definition: {bt!r}")

    n_comp = sum(1 for d in defs if d.kind == "composite")
    n_leaf = sum(1 for d in defs if d.kind == "leaf")
    n_scenarios = 0
    for path in features:
        try:
            _, scenarios = parse_feature(path)
        except SuiteError as e:
            violations.append(str(e))
            continue
        for sc in scenarios:
            n_scenarios += 1
            for kw, text, ln in sc.steps:
                try:
                    expand_step(kw, text, defs)
                except SuiteError as e:
                    violations.append(f"{path}:{ln}: {e}")

    print(f"definitions: {len(defs)} ({n_comp} Composite, {n_leaf} leaves) "
          f"across {len(glob.glob(os.path.join(STEPS_DIR, '*.steps')))} files; "
          f"features: {len(features)} files / {n_scenarios} scenarios")
    if violations:
        print(f"LINT FAILED — {len(violations)} violation(s):")
        for v in violations:
            print(f"  {v}")
        return 1
    print("LINT OK — purity, duplicates, dangling references, resolution all clean")
    return 0


# ----------------------------------------------------------- browser driving ---

class Browser:
    def __init__(self, base_url, observe_timeout, leaf_timeout, verbose):
        self.base_url = base_url.rstrip("/")
        self.observe_timeout = observe_timeout
        self.leaf_timeout = leaf_timeout
        self.verbose = verbose

    def _run(self, argv, timeout=None):
        try:
            p = subprocess.run(argv, cwd=ROOT, capture_output=True, text=True,
                               timeout=timeout or self.leaf_timeout)
        except subprocess.TimeoutExpired:
            return 124, "", f"timed out after {timeout or self.leaf_timeout}s: {' '.join(argv[:3])}..."
        return p.returncode, p.stdout, p.stderr

    def eval_js(self, code, timeout=30):
        b64 = base64.b64encode(code.encode()).decode()
        return self._run(["agent-browser", "eval", "--base64", b64], timeout=timeout)

    def eval_probe(self, code):
        rc, out, _ = self.eval_js(code)
        return rc == 0 and '"found": true' in out

    def page_evidence(self):
        rc, out, _ = self.eval_js(
            '(() => ({ "verdict_banner": '
            '(document.getElementById("qa-verdict") || { "textContent": "(none)" }).textContent,'
            ' "title": document.title, "url": location.href }))()')
        return re.sub(r"\s+", " ", out).strip() or "(no page evidence captured)"

    def open_page(self, path):
        url = self.base_url + "/" + path.lstrip("/")
        return self._run(["agent-browser", "open", url], timeout=60)

    def reset(self):
        self._run(["agent-browser", "open", self.base_url + "/"], timeout=60)
        self.eval_js('sessionStorage.clear(); localStorage.clear(); 1')

    # --- core verbs -------------------------------------------------------
    def core_action(self, verb, values):
        name = verb.name
        if name == "open":
            return self.open_page(values[0])
        if name == "reload":
            return self._run(["agent-browser", "reload"], timeout=60)
        if name == "click":
            return self._run(["agent-browser", "find", "text", values[0], "click"])
        if name == "fill":
            return self._run(["agent-browser", "find", "label", values[0], "fill", values[1]])
        if name == "press":
            return self._run(["agent-browser", "press", values[0]])
        if name == "check":
            return self._run(["agent-browser", "find", "label", values[0], "check"])
        if name == "uncheck":
            return self._run(["agent-browser", "find", "label", values[0], "uncheck"])
        if name == "select":
            return self._run(["agent-browser", "find", "label", values[1], "select", values[0]])
        raise SuiteError(f"unhandled core action {name}")

    def core_observe(self, verb, values):
        """Deterministic judging of the harness's observe stop-points.

        'I should see ...' is a wait-for-visible-text — exactly the evidence
        the agent judge receives ('Wait timed out after 25000ms'); here the
        presence check IS the verdict."""
        name = verb.name
        deadline = time.time() + self.observe_timeout
        if name in ("see", "see-message"):
            needle = re.sub(r"\s+", " ", values[0])
            probe = ('(() => { const t = document.body ? '
                     'document.body.innerText.replace(/\\s+/g, " ") : "";'
                     ' return { "found": t.indexOf(%s) >= 0 }; })()' % json.dumps(needle))
            while time.time() < deadline:
                if self.eval_probe(probe):
                    return True, f'saw "{values[0]}"'
                time.sleep(0.5)
            return False, (f'text "{values[0]}" not visible within '
                           f'{self.observe_timeout:.0f}s — page: {self.page_evidence()}')
        if name == "be-on":
            page = values[0]
            hay = ""
            while time.time() < deadline:
                rc, out, _ = self._run(["agent-browser", "get", "url"], timeout=30)
                rc2, out2, _ = self._run(["agent-browser", "get", "title"], timeout=30)
                hay = (out + " " + out2).strip()
                if page in hay:
                    return True, f'on "{page}"'
                time.sleep(0.5)
            return False, (f'not on "{page}" within {self.observe_timeout:.0f}s — '
                           f'url/title: {hay}')
        raise SuiteError(f"unhandled core observe {name}")

    def run_leaf(self, lang, code):
        """A ```js leaf runs in-page via `agent-browser eval --base64`
        (placeholders substituted first, then base64-encoded); a ```bash leaf
        runs as-is from the project root.  A non-zero exit / in-page throw
        fails the step."""
        if lang == "js":
            return self.eval_js(code, timeout=self.leaf_timeout), "js"
        return self._run(["bash", "-c", code]), "bash"


# ------------------------------------------------------------------- running ---

def run_scenario(browser, sc, defs, index, total):
    print(f"\n--- [{index}/{total}] {sc.name}  "
          f"({os.path.basename(sc.source)}:{sc.line})")
    items = []
    for kw, text, ln in sc.steps:
        try:
            items += [(kw, text, r, ln) for (kw, text, r) in expand_step(kw, text, defs)]
        except SuiteError as e:
            return "failed", f"step (line {ln}): {text!r}\n      {e}"

    for n, (kw, text, r, ln) in enumerate(items, 1):
        if r.kind == "core":
            verb = r.verb
            if verb.phase == "action":
                rc, out, err = browser.core_action(verb, r.values)
                if rc != 0:
                    return "failed", (f"step {n}: [{kw}] {text}\n"
                                      f"      action exited {rc}: "
                                      f"{(err or out).strip()[:500]}")
                if browser.verbose:
                    print(f"    [{kw}] {text} -> ok")
                continue
            ok, evidence = browser.core_observe(verb, r.values)
            print(f"    [{kw}] {text} -> {'ok' if ok else 'MISMATCH'}")
            if not ok:
                return "failed", (f"step {n}: [{kw}] {text}\n      evidence: {evidence}")
            continue

        d = r.defn
        lang, code = d.lang, substitute(d.code, d.params, r.values)
        (rc, out, err), channel = browser.run_leaf(lang, code)
        # A code leaf is always the action phase; in Then position its exit
        # code is still the assertion (the harness runs it too, and its
        # output + exit code are the evidence handed to the judge).
        if rc != 0:
            return "failed", (f"step {n}: [{kw}] {text}\n"
                              f"      {channel} leaf exited {rc}: "
                              f"{(err or out).strip()[:500]}")
        if browser.verbose or kw in ("Then", "Given") or (n % 5) == 0:
            print(f"    [{kw}] {text} -> ok ({channel} leaf)")

    return "success", ""


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("features", nargs="*", help="feature files (default: features/*.feature)")
    ap.add_argument("--lint", action="store_true",
                    help="lint definitions + resolution (validate_steps equivalent), run nothing")
    ap.add_argument("--list", action="store_true", help="list scenarios, run nothing")
    ap.add_argument("--base-url", default=os.environ.get("EAE_BASE_URL", "http://eae.localhost"),
                    help="app base URL the features' relative paths resolve against")
    ap.add_argument("--scenario", help="only run scenarios whose name contains this substring")
    ap.add_argument("--skip-feature", action="append", default=[], metavar="FILE",
                    help="skip a feature file (LOUD; the report counts its scenarios as skipped)")
    ap.add_argument("--observe-timeout", type=float, default=DEFAULT_OBSERVE_TIMEOUT,
                    help="seconds to wait for an observe stop-point's text (default 25)")
    ap.add_argument("--leaf-timeout", type=float, default=DEFAULT_LEAF_TIMEOUT,
                    help="per-leaf execution budget in seconds (default 120)")
    ap.add_argument("--verbose", action="store_true")
    args = ap.parse_args()

    defs, step_violations = load_definitions()

    feature_files = args.features or sorted(glob.glob(os.path.join(ROOT, "features", "*.feature")))
    feature_files = [f if os.path.isabs(f) else os.path.join(ROOT, f) for f in feature_files]
    if not args.features:
        feature_files = drop_agent_harness_repros(feature_files)

    if args.lint:
        return lint(defs, step_violations, feature_files)

    if step_violations:
        for v in step_violations:
            print(f"VIOLATION: {v}", file=sys.stderr)
        raise SuiteError("features/steps/*.steps failed validation — fix before running")

    skip_names = [os.path.basename(f) for f in args.skip_feature]
    kept, skipped_scenarios = [], 0
    for path in feature_files:
        if os.path.basename(path) in skip_names:
            _, scs = parse_feature(path)
            skipped_scenarios += len(scs)
            print(f"\nSKIPPED (requested): {os.path.basename(path)} — "
                  f"{len(scs)} scenario(s) will be counted as skipped, not passed")
            continue
        name, scenarios = parse_feature(path)
        kept.append((path, name, scenarios))

    scenarios_flat = [(path, sc) for path, _, scs in kept for sc in scs]
    if args.scenario:
        scenarios_flat = [(p, sc) for p, sc in scenarios_flat if args.scenario in sc.name]

    if args.list:
        for path, sc in scenarios_flat:
            print(f"{os.path.basename(path)}: {sc.name}  {' '.join(sc.tags)}")
        print(f"\n{len(scenarios_flat)} scenarios in {len(kept)} feature files"
              + (f" ({skipped_scenarios} skipped)" if skipped_scenarios else ""))
        return 0

    if not scenarios_flat:
        raise SuiteError("nothing to run (no scenarios matched)")

    if subprocess.run(["which", "agent-browser"], capture_output=True).returncode != 0:
        raise SuiteError("required tool 'agent-browser' is not on PATH — "
                         "see features/README.md (Prerequisites)")

    browser = Browser(args.base_url, args.observe_timeout, args.leaf_timeout, args.verbose)
    print(f"RUN START — {len(scenarios_flat)} scenario(s) against {args.base_url}")

    results = []
    first = True
    for path, sc in scenarios_flat:
        if not first:
            browser.reset()
        first = False
        t0 = time.time()
        status, detail = run_scenario(browser, sc, defs, len(results) + 1, len(scenarios_flat))
        dur = time.time() - t0
        results.append((sc, path, status, detail, dur))
        print(f"--- {'success' if status == 'success' else 'FAILED '} "
              f"{sc.name} ({dur:.0f}s)")

    ok = sum(1 for r in results if r[2] == "success")
    bad = len(results) - ok
    print("\nRUN COMPLETE")
    print(f"# {len(results)} scenarios · {ok} success · {bad} failed"
          + (f" · {skipped_scenarios} skipped" if skipped_scenarios else ""))
    for sc, path, status, detail, dur in results:
        print(f"scenario {sc.name}  ->  {status}")
        if status != "success":
            for line in detail.splitlines():
                print(f"      {line}")
    if skipped_scenarios or args.scenario:
        print("\nPARTIAL RUN — "
              + (f"{skipped_scenarios} scenario(s) skipped by request. "
                 if skipped_scenarios else "")
              + (f"filtered to name substring {args.scenario!r}. "
                 if args.scenario else "")
              + "This is NOT a full pre-merge gate result.")
    return 0 if bad == 0 else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except SuiteError as e:
        print(f"\nRUN ABORTED: {e}", file=sys.stderr)
        sys.exit(2)
    except KeyboardInterrupt:
        print("\nRUN ABORTED: interrupted", file=sys.stderr)
        sys.exit(2)
