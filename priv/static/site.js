const $ = selector => document.querySelector(selector);

window.addEventListener("pageshow", event => {
  if (event.persisted) location.reload();
});

function hidePassword(button, hide) {
  button.previousElementSibling.type = hide ? "password" : "text";
  button.setAttribute("aria-label", hide ? "Show password" : "Hide password");
  button.querySelector("use").setAttribute("href", "/static/icons.svg#" + (hide ? "eye" : "hidden"));
}

for (const button of document.querySelectorAll("[data-show-password]")) {
  button.onclick = () => hidePassword(button, button.previousElementSibling.type !== "password");
}

$("#copy")?.addEventListener("click", async () => {
  const key = $("#key");
  try {
    await navigator.clipboard.writeText(key.textContent);
    $("#copy span").textContent = "Copied";
  } catch {
    window.getSelection().selectAllChildren(key);
    $("#copy span").textContent = "Select and copy the key above";
  }
});

const password = $("#password");
password?.addEventListener("command", () => $("#account").close());
password?.addEventListener("close", () => {
  password.querySelector("form[action]").reset();
  hidePassword(password.querySelector("[data-show-password]"), true);
});
if (password?.hasAttribute("data-show")) password.showModal();

// Zev replaces attributes on every patch. A preview must respect both an open
// dialog and one the user dismissed while the preview was in flight.
const ledger = $("[data-zev-live]");
ledger?.addEventListener("zev:updating", ({detail: {fragment}}) => {
  const current = ledger.querySelector("[data-sheet]");
  const next = fragment.querySelector("[data-sheet]");
  const sameSheet = current?.dataset.sheet === next?.dataset.sheet;
  for (const dialog of ledger.querySelectorAll("dialog[open]")) {
    const target = fragment.getElementById(dialog.id);
    if (sameSheet && target) target.open = true;
    else dialog.close();
  }

  if (sameSheet || !next) return;
  ledger.addEventListener("zev:updated", () => {
    const dialog = ledger.querySelector("[data-sheet]");
    dialog.showModal();
    dialog.querySelector("[autofocus]")?.select();
  }, {once: true});
});

ledger?.addEventListener("zev:updated", () => {
  if (ledger.querySelector("[data-deleted]")) location.replace("/");
});
