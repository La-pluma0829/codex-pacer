const base = process.argv[2] ?? "http://127.0.0.1:18420";
const token = process.env.PACER_AUTH_TOKEN;
const headers = token ? { Authorization: `Bearer ${token}` } : {};

async function get(path) {
  const response = await fetch(base + path, { headers, redirect: "error", signal: AbortSignal.timeout(5000) });
  if (!response.ok) throw new Error(`${path} -> ${response.status}`);
  return response.json();
}

const health = await get("/v1/health");
const activities = await get("/v1/activities");
const quotas = await get("/v1/quotas");
console.log(JSON.stringify({ health, activities, quotas }, null, 2));
