// List page: copy the share link, and search your library to add books.
(() => {
  const copy = document.getElementById("copy-link");
  copy?.addEventListener("click", async () => {
    const input = document.getElementById("share-url");
    try { await navigator.clipboard.writeText(input.value); } // needs https or localhost
    catch { input.select(); document.execCommand("copy"); }
    copy.textContent = "Copied";
    setTimeout(() => { copy.textContent = "Copy"; }, 1500);
  });

  const q = document.getElementById("list-q");
  if (!q) return;
  const out = document.getElementById("list-results");
  const listId = q.dataset.list;
  let timer, ctrl;

  async function search() {
    ctrl?.abort();
    ctrl = new AbortController();
    const term = q.value.trim();
    if (term.length < 2) { out.replaceChildren(); return; }
    const res = await fetch(`/api/library?list=${listId}&q=${encodeURIComponent(term)}`, { signal: ctrl.signal });
    const books = await res.json();
    out.replaceChildren(...books.map((b) => {
      const li = document.createElement("li");
      const img = Object.assign(document.createElement("img"), { src: b.cover || "", alt: "" });
      img.onerror = () => img.replaceWith(Object.assign(document.createElement("span"), { className: "thumb blank" }));
      const info = document.createElement("div");
      info.className = "info";
      info.append(Object.assign(document.createElement("strong"), { textContent: b.title }),
                  Object.assign(document.createElement("div"), { className: "muted", textContent: [b.authors, b.year].filter(Boolean).join(" · ") }));
      const btn = Object.assign(document.createElement("button"), { type: "button", className: "small", textContent: b.on_list ? "On list" : "Add" });
      btn.disabled = b.on_list;
      li.append(img, info, btn);
      if (!b.on_list) li.addEventListener("click", () => add(b.id, li));
      return li;
    }));
    if (!books.length) out.replaceChildren(Object.assign(document.createElement("li"), { className: "muted", textContent: "No matches in your library. Add it under Add first." }));
  }

  async function add(id, li) {
    li.classList.add("adding");
    await fetch(`/lists/${listId}/items`, {
      method: "POST",
      headers: { Accept: "application/json" },
      body: new URLSearchParams({ "book_ids[]": id }),
    });
    window.location.reload();
  }

  q.addEventListener("input", () => { clearTimeout(timer); timer = setTimeout(search, 250); });
})();
