"use strict";

(() => {
  const plan = window.TEST_PLAN;
  const $ = (id) => document.getElementById(id);
  if (!plan || !Array.isArray(plan.sections)) {
    $("save-state").textContent = "Test catalog could not load. Check that plan.js is next to this page.";
    $("save-state").classList.add("error");
    document.querySelectorAll("[data-platform]").forEach((button) => { button.disabled = true; });
    return;
  }

  const STORAGE_KEY = "chahua-apple-testplan-v1";
  const FORMAT = "chahua-apple-test-run";
  const platforms = ["iOS", "macOS"];
  const labels = { pending: "Not run", acceptable: "Acceptable", "needs-work": "Needs work", blocked: "Blocked", "not-applicable": "Not applicable" };
  const symbols = { pending: "○", acceptable: "✓", "needs-work": "!", blocked: "—", "not-applicable": "∅" };
  const metaKeys = Array.from($("context-form").elements, (input) => input.name);
  const testsFor = (platform) => plan.sections.flatMap((section) => section.tests
    .filter((test) => test.platforms.includes(platform)).map((test) => ({ ...test, section })));
  const catalog = Object.fromEntries(platforms.map((platform) => [platform, testsFor(platform)]));
  const now = () => new Date().toISOString();
  const freshRun = (platform) => ({ startedAt: now(), updatedAt: now(), current: catalog[platform][0].id, meta: Object.fromEntries(metaKeys.map((key) => [key, ""])), results: {} });
  let runs = Object.fromEntries(platforms.map((platform) => [platform, freshRun(platform)]));
  let platform = null;
  let storageProblem = "";
  let writesPaused = false;
  let unsaved = false;
  let diskSnapshot = null;

  function validateRun(value, target) {
    if (!value || typeof value !== "object" || Array.isArray(value)) throw new Error("Missing run data.");
    if (typeof value.startedAt !== "string" || !Number.isFinite(Date.parse(value.startedAt))) throw new Error("Invalid run date.");
    if (typeof value.updatedAt !== "string" || !Number.isFinite(Date.parse(value.updatedAt))) throw new Error("Invalid update date.");
    if (!value.meta || typeof value.meta !== "object" || Array.isArray(value.meta)) throw new Error("Missing run details.");
    const meta = {};
    for (const key of metaKeys) {
      if (typeof value.meta[key] !== "string" || value.meta[key].length > (key === "environment" ? 20000 : 500)) throw new Error(`Invalid run detail: ${key}.`);
      meta[key] = value.meta[key];
    }
    if (!value.results || typeof value.results !== "object" || Array.isArray(value.results)) throw new Error("Missing test results.");
    const ids = new Set(catalog[target].map((test) => test.id));
    const results = {};
    for (const [id, result] of Object.entries(value.results)) {
      if (!ids.has(id)) throw new Error(`Unknown test for ${target}: ${id}. Use the matching test-plan version.`);
      if (!result || !Object.hasOwn(labels, result.status) || typeof result.notes !== "string" || result.notes.length > 50000 || typeof result.updatedAt !== "string" || !Number.isFinite(Date.parse(result.updatedAt))) throw new Error(`Invalid result: ${id}.`);
      results[id] = { status: result.status, notes: result.notes, updatedAt: result.updatedAt };
    }
    return { startedAt: value.startedAt, updatedAt: value.updatedAt, current: ids.has(value.current) ? value.current : catalog[target][0].id, meta, results };
  }

  try {
    diskSnapshot = localStorage.getItem(STORAGE_KEY);
    if (diskSnapshot) {
      const stored = JSON.parse(diskSnapshot);
      if (stored.schemaVersion !== 1 || stored.planVersion !== plan.version) throw new Error("Stored data uses a different test-plan version.");
      const loaded = Object.fromEntries(platforms.map((name) => [name, validateRun(stored.runs[name], name)]));
      runs = loaded;
    }
  } catch (error) {
    writesPaused = true;
    storageProblem = `Existing local data cannot be loaded: ${error.message} It has not been changed. Export session results before leaving.`;
  }

  function message(text, error = false) {
    if ($("save-state").textContent !== text) $("save-state").textContent = text;
    $("save-state").classList.toggle("error", error);
  }

  // Compare before writing so a second tab cannot silently replace this tab's notes.
  function save() {
    unsaved = true;
    if (writesPaused) { message(storageProblem, true); return; }
    try {
      if (localStorage.getItem(STORAGE_KEY) !== diskSnapshot) {
        writesPaused = true;
        storageProblem = "Another tab changed this plan. Export this session, then reload before continuing. Local saving is paused.";
        message(storageProblem, true);
        return;
      }
      const data = JSON.stringify({ schemaVersion: 1, planVersion: plan.version, runs });
      localStorage.setItem(STORAGE_KEY, data);
      diskSnapshot = data;
      unsaved = false;
      message("Saved locally · export to keep a backup");
    } catch (error) {
      storageProblem = `Local save failed (${error.message}). Export a backup before leaving; results are in memory only.`;
      message(storageProblem, true);
    }
  }

  function resultFor(id) { return runs[platform].results[id] || { status: "pending", notes: "", updatedAt: "" }; }
  function countsFor(name) {
    const counts = Object.fromEntries(Object.keys(labels).map((key) => [key, 0]));
    for (const test of catalog[name]) counts[runs[name].results[test.id]?.status || "pending"]++;
    return counts;
  }
  function renderLanding() {
    for (const name of platforms) {
      const counts = countsFor(name);
      const total = catalog[name].length;
      $(name === "iOS" ? "ios-progress" : "macos-progress").textContent = `${total - counts.pending} / ${total} recorded · ${counts["needs-work"]} need work · ${counts.blocked} blocked`;
    }
  }
  function renderSummary() {
    renderLanding();
    const counts = countsFor(platform);
    const total = catalog[platform].length;
    $("progress-label").textContent = `${total - counts.pending} of ${total} tests have a recorded result`;
    $("run-progress").max = total;
    $("run-progress").value = total - counts.pending;
    $("status-counts").replaceChildren(...Object.entries(labels).map(([status, label]) => {
      const span = document.createElement("span");
      span.className = `status-${status}`;
      span.textContent = `${symbols[status]} ${counts[status]} ${label}`;
      return span;
    }));
    $("run-verdict").textContent = counts.pending ? "Run in progress — not signed off" : counts["needs-work"] || counts.blocked ? "Review required — unresolved results" : "All tests assessed — review exclusions before sign-off";
  }
  function filteredTests() {
    const query = $("search").value.trim().toLowerCase();
    const status = $("status-filter").value;
    return catalog[platform].filter((test) => (status === "all" || resultFor(test.id).status === status) &&
      [test.id, test.title, test.section.title, ...test.checks].join(" ").toLowerCase().includes(query));
  }
  function renderNavigation() {
    const visible = filteredTests();
    const list = $("test-list");
    list.replaceChildren();
    for (const section of plan.sections) {
      const tests = visible.filter((test) => test.section.id === section.id);
      if (!tests.length) continue;
      const group = document.createElement("div");
      group.className = "test-group";
      const heading = document.createElement("h3");
      heading.textContent = `${section.title} · ${tests.length}`;
      group.append(heading);
      for (const test of tests) {
        const status = resultFor(test.id).status;
        const button = document.createElement("button");
        button.className = "test-link";
        button.dataset.testId = test.id;
        button.setAttribute("aria-label", `${test.title} — ${labels[status]}`);
        if (test.id === runs[platform].current) button.setAttribute("aria-current", "step");
        const marker = document.createElement("span");
        marker.className = `status-symbol status-${status}`;
        marker.textContent = symbols[status];
        marker.setAttribute("aria-hidden", "true");
        const title = document.createElement("span");
        title.textContent = test.title;
        button.append(marker, title);
        group.append(button);
      }
      list.append(group);
    }
    $("filter-count").textContent = `${visible.length} of ${catalog[platform].length} tests shown`;
    const index = visible.findIndex((test) => test.id === runs[platform].current);
    $("previous-test").disabled = index <= 0;
    $("next-test").disabled = !visible.length || index === visible.length - 1;
    $("next-unreviewed").disabled = !catalog[platform].some((test) => resultFor(test.id).status === "pending");
  }
  function fillList(id, values) {
    $(id).replaceChildren(...values.map((value) => {
      const item = document.createElement("li");
      item.textContent = value;
      return item;
    }));
  }
  function renderTest(focus = false) {
    const test = catalog[platform].find((item) => item.id === runs[platform].current);
    $("test-card").hidden = !test;
    $("empty-state").hidden = Boolean(test);
    if (!test) return;
    $("test-position").textContent = `${test.section.title} · ${catalog[platform].findIndex((item) => item.id === test.id) + 1} / ${catalog[platform].length}`;
    $("test-title").textContent = test.title;
    $("test-id").textContent = `${platform} / ${test.id}`;
    fillList("test-checks", test.checks);
    const result = resultFor(test.id);
    document.querySelectorAll('input[name="result"]').forEach((radio) => { radio.checked = radio.value === result.status; });
    $("test-notes").value = result.notes;
    renderTimestamp(result);
    if (focus) $("test-title").focus();
  }
  function renderTimestamp(result) {
    $("result-updated").textContent = result.updatedAt ? `Last recorded ${new Date(result.updatedAt).toLocaleString()}` : "No result recorded yet.";
  }
  function selectTest(id, focus = true) {
    runs[platform].current = id;
    save();
    renderNavigation();
    renderTest(focus);
  }
  function choosePlatform(name) {
    if (!catalog[name].some((test) => test.id === runs[name].current)) runs[name].current = catalog[name][0].id;
    platform = name;
    $("path-picker").hidden = true;
    $("workspace").hidden = false;
    $("path-title").textContent = `${name} checklist`;
    $("path-subtitle").textContent = name === "iOS" ? "iPhone and iPad · results are separate from the macOS run" : "Mac · results are separate from the iOS run";
    for (const input of $("context-form").elements) input.value = runs[name].meta[input.name];
    $("run-date").textContent = `Run started ${new Date(runs[name].startedAt).toLocaleString()} · catalog ${plan.version}`;
    $("run-details").open = !runs[name].meta.build;
    $("search").value = "";
    $("status-filter").value = "all";
    renderSummary();
    renderNavigation();
    renderTest();
    $("main").focus();
  }
  function showLanding() {
    platform = null;
    $("path-picker").hidden = false;
    $("workspace").hidden = true;
    renderLanding();
    $("main").focus();
  }
  function updateResult() {
    const current = runs[platform].current;
    if (!current) return;
    const status = document.querySelector('input[name="result"]:checked').value;
    const result = { status, notes: $("test-notes").value, updatedAt: now() };
    runs[platform].results[current] = result;
    runs[platform].updatedAt = result.updatedAt;
    save();
    renderSummary();
    renderNavigation();
    renderTimestamp(result);
  }
  function confirmAction(title, text) {
    $("confirm-title").textContent = title;
    $("confirm-message").textContent = text;
    const dialog = $("confirm-dialog");
    const form = dialog.querySelector("form");
    return new Promise((resolve) => {
      // A queued close event from the previous prompt must not resolve a new one.
      const finish = (confirmed) => {
        form.removeEventListener("submit", submit);
        dialog.removeEventListener("cancel", cancel);
        dialog.close();
        resolve(confirmed);
      };
      const submit = (event) => {
        event.preventDefault();
        finish(event.submitter?.value === "confirm");
      };
      const cancel = (event) => {
        event.preventDefault();
        finish(false);
      };
      form.addEventListener("submit", submit);
      dialog.addEventListener("cancel", cancel);
      dialog.showModal();
    });
  }
  function download(content, suffix, type) {
    const blob = new Blob([content], { type });
    const url = URL.createObjectURL(blob);
    const anchor = document.createElement("a");
    anchor.href = url;
    anchor.download = `chahua-${platform}-${new Date().toISOString().slice(0, 10)}.${suffix}`;
    document.body.append(anchor);
    anchor.click();
    anchor.remove();
    setTimeout(() => URL.revokeObjectURL(url), 1000);
  }
  function exportBackup() {
    return JSON.stringify({ format: FORMAT, schemaVersion: 1, planVersion: plan.version, exportedAt: now(), platform, run: runs[platform] }, null, 2);
  }
  function markdown(value) { return String(value).replace(/[\\`*_{}\[\]()<>#|!]/g, "\\$&"); }
  function exportReport() {
    const counts = countsFor(platform);
    const run = runs[platform];
    const lines = [`# Chahua ${platform} acceptance run`, "", `Catalog: ${plan.version}`, `Started: ${run.startedAt}`, `Exported: ${now()}`, "", "## Environment", ""];
    for (const [key, value] of Object.entries(run.meta)) lines.push(`- **${markdown(key)}:** ${markdown(value || "Not recorded")}`);
    lines.push("", "## Results", "", ...Object.entries(labels).map(([key, label]) => `- ${label}: ${counts[key]}`), "", "Recorded results are not automatic release approval. Review exclusions and unresolved tests.");
    for (const section of plan.sections) {
      const tests = catalog[platform].filter((test) => test.section.id === section.id);
      if (!tests.length) continue;
      lines.push("", `## ${markdown(section.title)}`);
      for (const test of tests) {
        const result = resultFor(test.id);
        lines.push("", `### ${markdown(test.id)} — ${markdown(test.title)}`, "", `**Result: ${labels[result.status]}**`, "", markdown(result.notes || "No notes."));
        if (result.updatedAt) lines.push("", `Recorded: ${result.updatedAt}`);
        if (result.status === "needs-work" || result.status === "blocked") {
          lines.push("", "Check:", ...test.checks.map((item) => `- ${markdown(item)}`));
        }
      }
    }
    return lines.join("\n") + "\n";
  }

  document.querySelectorAll("[data-platform]").forEach((button) => button.addEventListener("click", () => choosePlatform(button.dataset.platform)));
  $("change-path").addEventListener("click", showLanding);
  $("home-link").addEventListener("click", (event) => { event.preventDefault(); showLanding(); });
  $("context-form").addEventListener("submit", (event) => event.preventDefault());
  $("context-form").addEventListener("input", (event) => {
    if (!metaKeys.includes(event.target.name)) return;
    runs[platform].meta[event.target.name] = event.target.value;
    runs[platform].updatedAt = now();
    save();
  });
  $("test-list").addEventListener("click", (event) => {
    const button = event.target.closest("button[data-test-id]");
    if (button) selectTest(button.dataset.testId);
  });
  function applyFilters() {
    const visible = filteredTests();
    if (!visible.some((test) => test.id === runs[platform].current)) runs[platform].current = visible[0]?.id || null;
    save();
    renderNavigation();
    renderTest();
  }
  $("search").addEventListener("input", applyFilters);
  $("status-filter").addEventListener("change", applyFilters);
  $("result-options").addEventListener("change", updateResult);
  $("test-notes").addEventListener("input", () => {
    const current = runs[platform].current;
    if (!current) return;
    const result = { ...resultFor(current), notes: $("test-notes").value, updatedAt: now() };
    runs[platform].results[current] = result;
    runs[platform].updatedAt = result.updatedAt;
    save();
    renderTimestamp(result);
  });
  for (const [button, offset] of [["previous-test", -1], ["next-test", 1]]) $(button).addEventListener("click", () => {
    const visible = filteredTests();
    const index = visible.findIndex((test) => test.id === runs[platform].current);
    const test = visible[index + offset];
    if (test) selectTest(test.id);
  });
  $("next-unreviewed").addEventListener("click", () => {
    const tests = catalog[platform];
    const index = tests.findIndex((test) => test.id === runs[platform].current);
    const ordered = [...tests.slice(index + 1), ...tests.slice(0, index + 1)];
    const next = ordered.find((test) => resultFor(test.id).status === "pending");
    if (next) {
      $("search").value = "";
      $("status-filter").value = "all";
      selectTest(next.id);
    }
  });
  $("export-json").addEventListener("click", () => download(exportBackup(), "json", "application/json"));
  $("export-report").addEventListener("click", () => download(exportReport(), "md", "text/markdown;charset=utf-8"));
  $("import-run").addEventListener("click", () => $("import-file").click());
  $("import-file").addEventListener("change", async (event) => {
    const file = event.target.files[0];
    event.target.value = "";
    if (!file) return;
    const target = platform;
    try {
      if (file.size > 10000000) throw new Error("Backup exceeds 10 MB.");
      const backup = JSON.parse(await file.text());
      if (backup.format !== FORMAT || backup.schemaVersion !== 1) throw new Error("Not a supported Chahua test-plan backup.");
      if (backup.planVersion !== plan.version) throw new Error("Catalog version differs. Open the matching test-plan version.");
      if (backup.platform !== target) throw new Error(`This is a ${backup.platform} backup. Select that platform path first.`);
      const restored = validateRun(backup.run, target);
      if (!await confirmAction(`Restore ${target} backup?`, "This replaces the current results, notes, and run details for this platform only. Export the current run first if you need to keep it. The other platform is not changed.")) return;
      runs[target] = restored;
      save();
      choosePlatform(target);
    } catch (error) {
      message(`Backup not restored: ${error.message}`, true);
    }
  });
  $("reset-run").addEventListener("click", async () => {
    const target = platform;
    if (!await confirmAction(`Start a new ${target} run?`, "This clears this platform's current results, notes, and run details. Export a backup first. There is no undo. The other platform is not changed.")) return;
    runs[target] = freshRun(target);
    save();
    choosePlatform(target);
  });
  window.addEventListener("beforeunload", (event) => {
    if (unsaved) { event.preventDefault(); event.returnValue = ""; }
  });
  $("plan-version").textContent = plan.version;
  renderLanding();
  if (storageProblem) message(storageProblem, true);
})();
