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

if ($("[data-main]")) initLedger();

function initLedger() {
  const ledger = $("[data-main]");
  const main = Number(ledger.dataset.main);
  const editor = $("#category-editor form");
  const transfer = $("#transfer form");
  const deleting = $("#delete-category form");
  const dollars = new Intl.NumberFormat("en-US", {style: "currency", currency: "USD"});
  const display = cents => dollars.format(cents / 100);
  let categoryFunds = 0;

  function show(id) {
    const sheet = document.getElementById(id);
    const current = $("dialog[open]");
    if (current && id !== "delete-category") current.close();
    const error = sheet.querySelector("[role=alert]");
    if (error) error.hidden = true;
    sheet.showModal();
    sheet.scrollTop = 0;
    const input = sheet.querySelector('input:not([type="hidden"]):not([type="radio"])');
    if (input && id !== "password") {
      input.focus({preventScroll: true});
      input.select();
    }
  }

  function edit(row) {
    const data = row?.dataset;
    const name = row?.querySelector("[data-category-name]").textContent;
    categoryFunds = Number(data?.cents ?? 0);
    editor.action = row ? "/categories/" + data.id : "/categories";
    editor.elements.name.value = name ?? "";
    editor.elements.amount.value = data?.amount ?? "";
    editor.elements.amount.required = !!row;
    editor.elements.icon.value = data?.icon ?? "cart";
    $("#editor-title").textContent = row ? "Edit Category" : "New Category";
    editor.querySelector("button[type=submit]").textContent = row ? "Save Changes" : "Add Category";
    editor.querySelector("[data-open=delete-category]").hidden = !row;
    if (row) {
      deleting.action = editor.action + "/delete";
      deleting.querySelector("[data-confirm]").textContent =
        "Deleting “" + name + "” will return " + display(categoryFunds) + " to your main account.";
    }
    previewAllocation();
    show("category-editor");
  }

  function cents(field) {
    const raw = field.value.trim();
    if (!/^(?:\d{1,9}(?:\.\d{0,2})?|\.\d{1,2})$/.test(raw)) return 0;
    const [whole, fraction = ""] = raw.split(".");
    return Number(whole) * 100 + Number(fraction.padEnd(2, "0"));
  }

  function previewAllocation() {
    const delta = cents(editor.elements.amount) - categoryFunds;
    const note = $("#allocation-note");
    note.textContent = delta > main
      ? "You can allocate up to " + display(categoryFunds + main) + " to this category."
      : delta === 0
        ? display(main) + " available in Main."
        : display(Math.abs(delta)) + (delta > 0 ? " from Main. " : " back to Main. ") +
          "Main will have " + display(main - delta) + ".";
  }

  function previewTransfer() {
    const selected = transfer.elements.id.selectedOptions[0];
    const toMain = transfer.elements.direction.value === "to_main";
    const balance = Number(selected.dataset.cents);
    const amount = cents(transfer.elements.amount);
    const available = toMain ? balance : main;
    const source = toMain ? selected.textContent : "Main";
    const delta = toMain ? -amount : amount;
    $("#transfer-note").textContent = amount > 0 && amount <= available
      ? "After transfer, Main will have " + display(main - delta) + " and " +
        selected.textContent + " will have " + display(balance + delta) + "."
      : display(available) + " available in " + source + ".";
  }

  ledger.addEventListener("click", event => {
    const button = event.target.closest("button");
    if (!button) return;
    if (button.hasAttribute("data-close")) button.closest("dialog").close();
    if (button.hasAttribute("data-new")) edit(null);
    if (button.matches("[data-id]")) edit(button);
    if (button.dataset.open) {
      const id = button.dataset.open;
      if (id === "main-balance") $("#main-balance form").reset();
      if (id === "transfer" && transfer) {
        transfer.reset();
        previewTransfer();
      }
      show(id);
    }
  });
  for (const sheet of document.querySelectorAll("dialog")) {
    sheet.addEventListener("click", event => {
      if (event.target === sheet) sheet.close();
    });
  }
  $("#password").addEventListener("close", () => {
    $("#password form").reset();
    hidePassword($("#password [data-show-password]"), true);
  });
  editor.elements.amount.addEventListener("input", previewAllocation);
  transfer?.addEventListener("input", previewTransfer);
  for (const form of ledger.querySelectorAll("form[data-save]")) {
    form.addEventListener("submit", save);
  }
}

// Keep invalid drafts in the sheet. Only replace the page after a confirmed
// save so the server supplies the next balances and revision together.
async function save(event) {
  event.preventDefault();
  const form = event.currentTarget;
  const button = form.querySelector("button[type=submit]");
  if (button.disabled) return;
  button.disabled = true;
  const error = form.querySelector("[role=alert]");
  error.hidden = true;
  const fields = new URLSearchParams(new FormData(form));
  if (fields.has("amount")) {
    const value = fields.get("amount").trim();
    fields.set("amount", !value && !form.elements.amount.required ? "0" : value);
  }
  try {
    const response = await fetch(form.action, {method: "POST", body: fields});
    if ([401, 403].includes(response.status)) return location.replace("/login");
    const data = await response.json();
    if (response.ok) {
      if (data.location) return location.replace(data.location);
      return location.reload();
    }
    error.textContent = data.message || "Couldn’t save this change. Refresh your ledger.";
    if (response.status === 409 || response.status === 404 || response.status >= 500) {
      const link = document.createElement("a");
      link.href = "/";
      link.textContent = "Refresh Ledger";
      error.append(link);
    }
  } catch {
    error.textContent = "Couldn’t confirm the change. Refresh and check your ledger before trying again.";
  }
  error.hidden = false;
  button.disabled = false;
}
