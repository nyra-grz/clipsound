// Meldungen und gesperrte Sounds.
// Gesperrt wird über die Prüfsumme (sha256): Der Sound verschwindet aus allen Lobbys und Clans und wird nicht mehr
// durchgeleitet. In den Listen wird dabei nichts gelöscht, eine Sperre lässt sich also zurücknehmen.
//
//   POST /api/reports        {name, sound?, place?, reason, text, email?}  → {ok}       (ohne Konto)
//   GET  /api/admin/reports  (Admin-Konto)                                → {reports, blocked}
//   POST /api/admin/block    (Admin-Konto) {id, name?, on}                → {ok}
//   POST /api/admin/report   (Admin-Konto) {id, done}                     → {ok}
const clans = require('./clans');

const REASONS = { urheberrecht: 'Urheberrecht', beleidigung: 'Beleidigung oder Hetze', illegal: 'Anderer illegaler Inhalt', sonstiges: 'Sonstiges' };
const MAX_REPORTS = 5; // pro IP in 10 Minuten
const isId = id => typeof id === 'string' && /^[0-9a-f]{64}$/.test(id);
const text = (v, max) => String(v ?? '').replace(/[\u0000-\u0008\u000b-\u001f\u007f]/g, ' ').trim().slice(0, max);

const blocked = new Set();
const isBlocked = id => blocked.has(id);

async function migrate(db) {
  await db.query(`
    CREATE TABLE IF NOT EXISTS sound_reports (
      id         bigserial PRIMARY KEY,
      sound_id   text,
      sound_name text NOT NULL,
      place      text NOT NULL DEFAULT '',
      reason     text NOT NULL,
      message    text NOT NULL,
      email      text,
      done       boolean NOT NULL DEFAULT false,
      created_at timestamptz NOT NULL DEFAULT now()
    );
    CREATE TABLE IF NOT EXISTS blocked_sounds (
      id         text PRIMARY KEY,
      name       text NOT NULL DEFAULT '',
      active     boolean NOT NULL DEFAULT true,
      changed_at timestamptz NOT NULL DEFAULT now()
    );
  `);
  blocked.clear();
  for (const r of (await db.query('SELECT id FROM blocked_sounds WHERE active')).rows) blocked.add(r.id);
}

const recent = new Map(); // ip → [zeitpunkte], nur im Arbeitsspeicher
function tooMany(ip) {
  const now = Date.now();
  for (const [k, l] of recent) if (!l.some(t => now - t < 600000)) recent.delete(k);
  const list = (recent.get(ip) || []).filter(t => now - t < 600000);
  if (list.length >= MAX_REPORTS) return true;
  recent.set(ip, [...list, now]);
  return false;
}

async function mailAdmins(admins, r) {
  const key = process.env.RESEND_API_KEY;
  if (!key) { console.log(`[DEV] Meldung ${r.id}: ${r.name}`); return; }
  const res = await fetch('https://api.resend.com/emails', {
    method: 'POST',
    headers: { Authorization: `Bearer ${key}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({
      from: process.env.MAIL_FROM || 'ClipSound <onboarding@resend.dev>', to: [...admins],
      subject: `ClipSound-Meldung ${r.id}: ${r.name}`.replace(/\s+/g, ' '),
      text: `Sound: ${r.name}\nWo: ${r.place || '-'}\nGrund: ${REASONS[r.reason]}\nKontakt: ${r.email || '-'}\n\n${r.message}\n\nAnsehen und sperren: ${r.base}/moderation`,
    }),
  });
  if (!res.ok) console.error('Meldungs-Mail fehlgeschlagen', res.status);
}

/** true = hier beantwortet. ctx: {db, readBody, json, ip, admins:Set<email>, blockedChanged(id)} */
async function handle(req, res, p, ctx) {
  const { db, readBody, json, admins } = ctx;
  if (p !== '/api/reports' && !p.startsWith('/api/admin/')) return false;
  const done = (code, data) => { json(res, code, data); return true; };
  let b = {};
  if (req.method === 'POST') {
    try { b = JSON.parse(String(await readBody(req, 16 * 1024)) || '{}') || {}; }
    catch (e) { if (e.status) throw e; return done(400, { error: 'Ungültige Anfrage' }); }
  }

  if (p === '/api/reports' && req.method === 'POST') {
    const r = { name: text(b.name, 120), place: text(b.place, 80), reason: String(b.reason), message: text(b.text, 3000), email: text(b.email, 160) };
    if (!r.name) return done(400, { error: 'Bitte angeben, um welchen Sound es geht' });
    if (!Object.hasOwn(REASONS, r.reason)) return done(400, { error: 'Bitte einen Grund wählen' });
    if (r.message.length < 10) return done(400, { error: 'Bitte kurz beschreiben, was nicht passt' });
    if (r.email && !/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(r.email)) return done(400, { error: 'Die E-Mail-Adresse stimmt nicht' });
    if (tooMany(ctx.ip)) return done(429, { error: 'Zu viele Meldungen, bitte in ein paar Minuten nochmal' });
    let sound = isId(b.sound) ? b.sound : null;
    // Ohne Prüfsumme: über Lobby-Code und Dateinamen suchen, solange die Lobby offen ist
    if (!sound && /^[A-Za-z0-9]{5}$/.test(r.place)) {
      const { rows } = await db.query(
        "SELECT id FROM lobby_sounds WHERE code = $1 AND (lower(name) = lower($2) OR lower(regexp_replace(name, '\\.[^.]+$', '')) = lower($2))",
        [r.place.toUpperCase(), r.name]);
      if (rows.length === 1) sound = rows[0].id;
    }
    const { rows } = await db.query(
      'INSERT INTO sound_reports (sound_id, sound_name, place, reason, message, email) VALUES ($1,$2,$3,$4,$5,$6) RETURNING id',
      [sound, r.name, r.place, r.reason, r.message, r.email || null]);
    done(200, { ok: true });
    mailAdmins(admins, { ...r, id: rows[0].id, base: 'https://' + (process.env.RAILWAY_PUBLIC_DOMAIN || 'rooms-production-8e28.up.railway.app') })
      .catch(e => console.error('Meldungs-Mail', e.message));
    return true;
  }

  if (p.startsWith('/api/admin/')) {
    const me = await clans.authUser(db, req);
    if (!me) return done(401, { error: 'Nicht eingeloggt' });
    if (!me.verified || !admins.has(me.email.toLowerCase())) return done(403, { error: 'Nur für das Admin-Konto' });

    if (p === '/api/admin/reports' && req.method === 'GET') {
      const reports = (await db.query('SELECT * FROM sound_reports ORDER BY done, created_at DESC LIMIT 200')).rows
        .map(r => ({ ...r, reason: REASONS[r.reason] || r.reason, blocked: !!r.sound_id && isBlocked(r.sound_id) }));
      const list = (await db.query('SELECT id, name, changed_at FROM blocked_sounds WHERE active ORDER BY changed_at DESC')).rows;
      return done(200, { reports, blocked: list });
    }
    if (p === '/api/admin/block' && req.method === 'POST') {
      if (!isId(b.id) || typeof b.on !== 'boolean') return done(400, { error: 'Prüfsumme fehlt' });
      await db.query(
        `INSERT INTO blocked_sounds (id, name, active) VALUES ($1, $2, $3)
         ON CONFLICT (id) DO UPDATE SET active = $3, changed_at = now()`, [b.id, text(b.name, 120), b.on]);
      if (b.on) blocked.add(b.id); else blocked.delete(b.id);
      await ctx.blockedChanged(b.id);
      return done(200, { ok: true });
    }
    if (p === '/api/admin/report' && req.method === 'POST') {
      if (!/^\d{1,18}$/.test(String(b.id)) || typeof b.done !== 'boolean') return done(400, { error: 'Meldung fehlt' });
      await db.query('UPDATE sound_reports SET done = $2 WHERE id = $1', [b.id, b.done]);
      return done(200, { ok: true });
    }
  }
  return done(404, { error: 'Nicht gefunden' });
}

module.exports = { migrate, handle, isBlocked };
