const assert = require("node:assert/strict");
const fs = require("node:fs");
const { test, describe } = require("node:test");
const { launchFence, waitForEditorValue, waitForPath, sendFromElm, MOD } = require("./helpers");

const treeCommand = (app, command, target = null) => sendFromElm(app, { tag: "treeCommand", command, path: target });

async function typeName(window, name) {
  const input = window.getByTestId("tree-name-input");
  await input.waitFor();
  await input.fill(name);
  await input.press("Enter");
}

const files = { "a.md": "# A\n", "b.md": "# B\n", "sub/c.md": "# C\n" };

const waitForTitle = (window, name) =>
  window.waitForFunction((want) => document.querySelector("[data-testid=titlebar-filename]")?.textContent === want, name, {
    timeout: 10000,
  });

describe("file tree", () => {
  test("clicking a file loads it into the editor and selects it", async () => {
    const fence = await launchFence({ files, open: "a.md" });
    try {
      const { window } = fence;
      await window.getByTestId("tree-file").filter({ hasText: "b.md" }).click();
      await waitForEditorValue(window, "# B\n");
      assert.equal(await window.getByTestId("titlebar-filename").textContent(), "b.md");
      await window.locator("[data-testid=tree-file].selected", { hasText: "b.md" }).waitFor();
    } finally {
      await fence.close();
    }
  });

  test("expanding a directory lists its markdown files", async () => {
    const fence = await launchFence({ files, open: "a.md" });
    try {
      const { window } = fence;
      assert.equal(await window.getByTestId("tree-file").filter({ hasText: "c.md" }).count(), 0);
      await window.getByTestId("tree-dir").filter({ hasText: "sub" }).click();
      await window.getByTestId("tree-file").filter({ hasText: "c.md" }).waitFor();
      await window.getByTestId("tree-file").filter({ hasText: "c.md" }).click();
      await waitForEditorValue(window, "# C\n");
    } finally {
      await fence.close();
    }
  });

  test("arrow keys move focus and Enter opens the focused file", async () => {
    const fence = await launchFence({ files, open: "a.md" });
    try {
      const { window } = fence;
      await window.getByTestId("tree-file").filter({ hasText: "a.md" }).click();
      // a.md -> b.md is the next visible row after the root and a.md.
      await window.keyboard.press("ArrowDown");
      await window.keyboard.press("Enter");
      await waitForEditorValue(window, "# B\n");
      await window.keyboard.press("ArrowUp");
      await window.keyboard.press("Enter");
      await waitForEditorValue(window, "# A\n");
    } finally {
      await fence.close();
    }
  });

  test("clicking the sidebar background hands the keyboard to the file tree", async () => {
    const fence = await launchFence({ files, open: "a.md" });
    try {
      const { window } = fence;
      // The click lands on the panel, not on a row.
      await window.getByTestId("sidebar").locator(".sidebar-title").click();
      await window.waitForFunction(() => document.activeElement?.classList.contains("file-tree-item"));
      // The tree owns the keyboard, so the arrow keys navigate from there.
      await window.keyboard.press("ArrowDown");
      await waitForEditorValue(window, "# B\n");
    } finally {
      await fence.close();
    }
  });

  test("the toggle shortcut puts the keyboard in the file tree", async () => {
    const fence = await launchFence({ files, open: "a.md" });
    try {
      const { window } = fence;
      // The sidebar is open but the keyboard is in the editor: one press
      // hands it to the tree instead of closing the sidebar.
      await window.keyboard.press(`${MOD}+1`);
      await window.getByTestId("sidebar").waitFor();
      await window.waitForFunction(() => document.activeElement?.classList.contains("file-tree-item"));
    } finally {
      await fence.close();
    }
  });

  test("the toggle shortcut opens a hidden sidebar with the keyboard in the tree", async () => {
    const fence = await launchFence({ files, open: "a.md" });
    try {
      const { window } = fence;
      await window.getByTestId("tree-file").filter({ hasText: "a.md" }).click();
      await window.waitForFunction(() => document.activeElement?.classList.contains("file-tree-item"));
      await window.keyboard.press(`${MOD}+1`);
      await window.getByTestId("sidebar").waitFor({ state: "detached" });
      // Showing it again puts the keyboard straight into the tree.
      await window.keyboard.press(`${MOD}+1`);
      await window.getByTestId("sidebar").waitFor({ state: "attached" });
      await window.waitForFunction(() => document.activeElement?.classList.contains("file-tree-item"));
    } finally {
      await fence.close();
    }
  });

  test("the toggle shortcut closes a focused sidebar and returns the keyboard to the editor", async () => {
    const fence = await launchFence({ files, open: "a.md" });
    try {
      const { window } = fence;
      await window.getByTestId("tree-file").filter({ hasText: "a.md" }).click();
      await window.waitForFunction(() => document.activeElement?.classList.contains("file-tree-item"));
      await window.keyboard.press(`${MOD}+1`);
      await window.getByTestId("sidebar").waitFor({ state: "detached" });
      await window.waitForFunction(() => document.activeElement?.id === "veditor-input");
    } finally {
      await fence.close();
    }
  });

  test("Escape in the file tree returns the keyboard to the editor", async () => {
    const fence = await launchFence({ files, open: "a.md" });
    try {
      const { window } = fence;
      await window.getByTestId("tree-file").filter({ hasText: "a.md" }).click();
      await window.waitForFunction(() => document.activeElement?.classList.contains("file-tree-item"));
      await window.keyboard.press("Escape");
      await window.waitForFunction(() => document.activeElement?.id === "veditor-input");
    } finally {
      await fence.close();
    }
  });

  test("holding the arrow key only loads the document it lands on", async () => {
    const many = { "a.md": "# A\n", "b.md": "# B\n", "c.md": "# C\n", "d.md": "# D\n", "e.md": "# E\n" };
    const fence = await launchFence({ files: many, open: "a.md" });
    try {
      const { window } = fence;
      // Click a neighbour first: that leaves the tree with the keyboard and a
      // document that has fully settled, so the presses below are the only
      // thing in flight.
      await window.getByTestId("tree-file").filter({ hasText: "b.md" }).click();
      await waitForEditorValue(window, "# B\n");
      await window.evaluate(() => {
        window.__applied = [];
        const title = document.querySelector("[data-testid=titlebar-filename]");
        new MutationObserver(() => {
          if (title.textContent) window.__applied.push(title.textContent);
        }).observe(title, { childList: true, characterData: true, subtree: true });
      });
      // Three presses inside one coalescing window: the cursor moves on every
      // one, but only the row it lands on is read and parsed.
      await window.keyboard.press("ArrowDown");
      await window.keyboard.press("ArrowDown");
      await window.keyboard.press("ArrowDown");
      await waitForEditorValue(window, "# E\n");
      const applied = await window.evaluate(() => window.__applied);
      assert.equal(applied.at(-1), "e.md", "the row the cursor lands on must be the one shown");
      assert.ok(applied.length <= 2, `expected the presses to coalesce, but ${applied.length} documents were opened`);
    } finally {
      await fence.close();
    }
  });

  test("a single press still opens the focused file", async () => {
    const many = { "a.md": "# A\n", "b.md": "# B\n", "c.md": "# C\n", "d.md": "# D\n", "e.md": "# E\n" };
    const fence = await launchFence({ files: many, open: "a.md" });
    try {
      const { window } = fence;
      await window.getByTestId("tree-file").filter({ hasText: "b.md" }).click();
      await waitForEditorValue(window, "# B\n");
      await window.keyboard.press("ArrowDown");
      await waitForEditorValue(window, "# C\n");
    } finally {
      await fence.close();
    }
  });

  test("a response that lands after the cursor moved on does not drag it back", async () => {
    const many = { "a.md": "# A\n", "b.md": "# B\n", "c.md": "# C\n", "d.md": "# D\n" };
    const fence = await launchFence({ files: many, open: "a.md" });
    try {
      const { window } = fence;
      // Click b.md and press ArrowDown without waiting for b.md's read to come
      // back. The late response for b.md must not pull the cursor back off
      // c.md, and c.md must still load.
      await window.getByTestId("tree-file").filter({ hasText: "b.md" }).click();
      await window.keyboard.press("ArrowDown");
      await waitForEditorValue(window, "# C\n");
      const focused = await window.evaluate(() => document.querySelector(".file-tree-item[tabindex='0']")?.dataset?.path?.split("/").pop());
      assert.equal(focused, "c.md", "the cursor must stay on the row the arrow moved it to");
      // And it keeps working from there.
      await window.keyboard.press("ArrowDown");
      await waitForEditorValue(window, "# D\n");
    } finally {
      await fence.close();
    }
  });

  test("New File creates the file, shows it in the tree and opens it", async () => {
    const fence = await launchFence({ files, open: "a.md" });
    try {
      const { window } = fence;
      await treeCommand(fence.app, "newFile");
      await typeName(window, "fresh.md");

      await window.getByTestId("tree-file").filter({ hasText: "fresh.md" }).waitFor({ timeout: 10000 });
      assert.equal(await fs.promises.readFile(fence.file("fresh.md"), "utf-8"), "");
      await waitForTitle(window, "fresh.md");
    } finally {
      await fence.close();
    }
  });

  test("New File lands in the selected directory", async () => {
    const fence = await launchFence({ files, open: "a.md" });
    try {
      const { window } = fence;
      await window.getByTestId("tree-dir").filter({ hasText: "sub" }).click();
      await treeCommand(fence.app, "newFile", fence.file("sub"));
      await typeName(window, "inner.md");

      await window.getByTestId("tree-file").filter({ hasText: "inner.md" }).waitFor({ timeout: 10000 });
      assert.equal(await fs.promises.readFile(fence.file("sub/inner.md"), "utf-8"), "");
    } finally {
      await fence.close();
    }
  });

  test("New Folder creates a directory", async () => {
    const fence = await launchFence({ files, open: "a.md" });
    try {
      await treeCommand(fence.app, "newFolder");
      await typeName(fence.window, "ideas");

      // The tree only shows directories holding markdown, so check the disk.
      await waitForPath(fence.file("ideas"));
      assert.equal((await fs.promises.stat(fence.file("ideas"))).isDirectory(), true);
    } finally {
      await fence.close();
    }
  });

  test("Escape cancels a creation and nothing is written", async () => {
    const fence = await launchFence({ files, open: "a.md" });
    try {
      const { window } = fence;
      await treeCommand(fence.app, "newFile");
      const input = window.getByTestId("tree-name-input");
      await input.waitFor();
      await input.fill("cancelled.md");
      await input.press("Escape");

      await window.getByTestId("tree-name-input").waitFor({ state: "detached" });
      assert.equal(fs.existsSync(fence.file("cancelled.md")), false);
    } finally {
      await fence.close();
    }
  });

  test("renaming the open file moves it on disk and follows it in the title", async () => {
    const fence = await launchFence({ files, open: "a.md" });
    try {
      const { window } = fence;
      await treeCommand(fence.app, "rename", fence.file("a.md"));
      await typeName(window, "renamed.md");

      await waitForPath(fence.file("renamed.md"));
      assert.equal(await fs.promises.readFile(fence.file("renamed.md"), "utf-8"), "# A\n");
      assert.equal(fs.existsSync(fence.file("a.md")), false);
      await waitForTitle(window, "renamed.md");
    } finally {
      await fence.close();
    }
  });

  test("a name that already exists is reported and changes nothing", async () => {
    const fence = await launchFence({ files, open: "a.md" });
    try {
      const { window } = fence;
      await treeCommand(fence.app, "newFile");
      await typeName(window, "b.md");

      await window.getByTestId("error-banner").waitFor({ timeout: 10000 });
      assert.match(await window.getByTestId("error-banner").textContent(), /already exists/);
      assert.equal(await fs.promises.readFile(fence.file("b.md"), "utf-8"), "# B\n");
    } finally {
      await fence.close();
    }
  });

  // The freedesktop trash spec wants a .Trash directory on the file's own
  // filesystem; CI's temp dir has none, so gio refuses and nothing is deleted.
  test("Move to Trash removes the file from the workspace and the tree", { skip: process.platform === "linux" && "no desktop trash service" }, async () => {
    const fence = await launchFence({ files, open: "a.md" });
    try {
      const { window } = fence;
      await treeCommand(fence.app, "trash", fence.file("b.md"));

      await window.getByTestId("tree-file").filter({ hasText: "b.md" }).waitFor({ state: "detached", timeout: 10000 });
      assert.equal(fs.existsSync(fence.file("b.md")), false);
    } finally {
      await fence.close();
    }
  });

  test("files created and deleted on disk appear and disappear", async () => {
    const fence = await launchFence({ files, open: "a.md" });
    try {
      const { window } = fence;
      await fs.promises.writeFile(fence.file("new.md"), "# New\n", "utf-8");
      await window.getByTestId("tree-file").filter({ hasText: "new.md" }).waitFor({ timeout: 10000 });
      await fs.promises.rm(fence.file("new.md"));
      await window.getByTestId("tree-file").filter({ hasText: "new.md" }).waitFor({ state: "detached", timeout: 10000 });
    } finally {
      await fence.close();
    }
  });
});
