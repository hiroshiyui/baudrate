// The browser's push subscription and the account it was turned on for.
//
// The server keeps a subscription only as long as the session that made it
// (ADR 0099), so it has to be handed over again after signing in. That happens
// only for the account that turned push on in this browser: on a shared one,
// the next member must not start receiving pushes they never asked for.

const OWNER_KEY = "baudrate:push-owner"
const SYNCED_KEY = "baudrate:push-synced"

const read = (store, key) => {
  try { return store.getItem(key) } catch (_e) { return null }
}
const write = (store, key, value) => {
  try { value === null ? store.removeItem(key) : store.setItem(key, value) } catch (_e) { /* private mode */ }
}

export const currentUserId = () =>
  document.querySelector('meta[name="current-user-id"]')?.content || null

export const ownsPush = () => {
  const user = currentUserId()
  return user !== null && read(localStorage, OWNER_KEY) === user
}

export const forgetPushOwner = () => write(localStorage, OWNER_KEY, null)

const toBase64Url = (buffer) =>
  btoa(String.fromCharCode(...new Uint8Array(buffer)))
    .replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")

export const saveSubscription = async (subscription) => {
  const user = currentUserId()
  const response = await fetch("/api/push-subscriptions", {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "x-csrf-token": document.querySelector('meta[name="csrf-token"]')?.content,
    },
    body: JSON.stringify({
      endpoint: subscription.endpoint,
      p256dh: toBase64Url(subscription.getKey("p256dh")),
      auth: toBase64Url(subscription.getKey("auth")),
      user_agent: navigator.userAgent,
    }),
  })
  if (response.ok) {
    write(localStorage, OWNER_KEY, user)
    write(sessionStorage, SYNCED_KEY, user)
  }
  return response
}

// Once per tab and sign-in. A page without a signed-in member (the sign-in page
// among them) clears the mark.
export const syncPushSubscription = async () => {
  const user = currentUserId()
  if (user === null) return write(sessionStorage, SYNCED_KEY, null)
  if (!ownsPush() || read(sessionStorage, SYNCED_KEY) === user) return
  if (!("serviceWorker" in navigator) || !("PushManager" in window)) return

  try {
    const registration = await navigator.serviceWorker.ready
    const subscription = await registration.pushManager.getSubscription()
    if (subscription) await saveSubscription(subscription)
    else forgetPushOwner()
  } catch (_e) { /* offline: the next page tries again */ }
}

// Unsent text of the member signing out stays readable in a shared browser.
export const clearDraftsOnSignOut = () => {
  document.addEventListener("click", (event) => {
    if (!event.target.closest?.('a[href="/logout"]')) return
    const prefix = `draft:u${currentUserId()}:`
    try {
      Object.keys(localStorage).filter((k) => k.startsWith(prefix)).forEach((k) => localStorage.removeItem(k))
    } catch (_e) { /* private mode */ }
  }, true)
}
