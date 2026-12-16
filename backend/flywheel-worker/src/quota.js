export class FlywheelQuota {
  constructor(state, env) {
    this.storage = state.storage;
    this.env = env;
  }

  async fetch(request) {
    if (request.method !== 'POST') return new Response(null, { status: 405 });
    const limit = Number(this.env.DAILY_REQUEST_LIMIT);
    if (!Number.isSafeInteger(limit) || limit < 1) {
      return new Response(null, { status: 503 });
    }
    const day = new Date().toISOString().slice(0, 10);
    const accepted = await this.storage.transaction(async transaction => {
      const current = await transaction.get('daily');
      const count = current?.day === day ? current.count : 0;
      if (!Number.isSafeInteger(count) || count < 0 || count >= limit) return false;
      await transaction.put('daily', { day, count: count + 1 });
      return true;
    });
    return new Response(null, { status: accepted ? 204 : 429 });
  }
}