// ai-tasks: AI 앱(피클 등)이 일정을 읽고 · 추가 · 수정 · 삭제하는 주소 (설정 → AI 연결 → 주소로 연결)
//
//   GET  ?k=<열쇠>[&from=YYYY-MM-DD&to=YYYY-MM-DD]   일정 보기 (생략하면 지난 7일 ~ 60일 뒤)
//   POST ?k=<열쇠>   JSON { "action": "add" | "update" | "delete", ... }
//
// - 열쇠는 보드 코드와 다른 AI 앱용 열쇠다 (설정에서 만들고, 새로 만들거나 연결을 끊으면 이전 열쇠는 막힘).
// - 날짜 · 시각은 모두 한국 시간. 저장은 앱과 같은 DB 함수(app.upsert_task)를 쓴다.
// - 지우기는 직접 만든 일정만. 스마트캠퍼스에서 가져온 일정은 앱에서 지운다.

import { createClient } from "npm:@supabase/supabase-js@2";

const HEAD = {
  "Content-Type": "application/json; charset=utf-8",
  "Cache-Control": "no-store",
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "content-type, authorization",
  "Access-Control-Allow-Methods": "GET, POST, PATCH, DELETE, OPTIONS",
};
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: HEAD });
class Bad extends Error { constructor(public code: string, msg: string, public status = 400) { super(msg); } }

const KST = 9 * 3600e3;
const p2 = (n: number) => String(n).padStart(2, "0");
// ISO(UTC) → 한국 날짜 · 시각
function kst(iso: string) {
  const d = new Date(new Date(iso).getTime() + KST);
  return { date: `${d.getUTCFullYear()}-${p2(d.getUTCMonth() + 1)}-${p2(d.getUTCDate())}`, time: `${p2(d.getUTCHours())}:${p2(d.getUTCMinutes())}` };
}
const addDays = (date: string, n: number) => {
  const d = new Date(`${date}T00:00:00Z`); d.setUTCDate(d.getUTCDate() + n);
  return `${d.getUTCFullYear()}-${p2(d.getUTCMonth() + 1)}-${p2(d.getUTCDate())}`;
};
const isDate = (s: unknown): s is string => typeof s === "string" && /^\d{4}-\d{2}-\d{2}$/.test(s) && !isNaN(new Date(`${s}T00:00:00Z`).getTime())
  && kst(new Date(`${s}T00:00:00+09:00`).toISOString()).date === s;
const isTime = (s: unknown): s is string => typeof s === "string" && /^([01]\d|2[0-3]):[0-5]\d$/.test(s);
const toIso = (date: string, time: string) => new Date(`${date}T${time}:00+09:00`).toISOString();

const KIND: Record<string, string> = {
  assignment: "assignment", 과제: "assignment", exam: "exam", 시험: "exam",
  etc: "etc", 기타: "etc", 일정: "etc", todo: "todo", 할일: "todo", "할 일": "todo",
};

type Task = Record<string, any>;
type EtcType = { id: string; name: string };

// 앱의 일정 → AI가 읽기 쉬운 모양
function shape(t: Task, etc: EtcType[]) {
  const s = kst(t.due);
  const e = t.endAt ? kst(t.endAt) : null;
  const isTodo = t.kind === "etc" && t.etcType === "todo";
  return {
    id: t.id,
    kind: isTodo ? "todo" : t.kind,                      // assignment(과제) · exam(시험) · etc(기타 일정) · todo(할 일)
    etcType: t.kind === "etc" && !isTodo ? (etc.find((x) => x.id === t.etcType)?.name ?? null) : null,
    title: t.title, subject: t.subject || null,
    date: s.date, time: t.allDay ? null : s.time,
    endTime: !t.allDay && e && e.date === s.date ? e.time : null,
    allDay: !!t.allDay, done: !!t.done, starred: !!t.starred,
    location: t.location || null, memo: t.memo || null,
    source: t.source === "canvas" ? "스마트캠퍼스" : "직접 추가",
  };
}

const str = (v: unknown, max: number, field: string) => {
  if (typeof v !== "string") throw new Bad("bad_" + field, `${field}은(는) 글자여야 해요`);
  const s = v.trim();
  if (s.length > max) throw new Bad("too_long_" + field, `${field}은(는) ${max}자까지예요`);
  return s;
};

function etcTypeId(name: unknown, etc: EtcType[]) {
  if (typeof name !== "string" || !name.trim()) return null;
  const n = name.trim();
  const hit = etc.find((x) => x.id === n || x.name === n);
  if (!hit) throw new Bad("unknown_etcType", `없는 기타 종류예요. 쓸 수 있는 종류: ${etc.map((x) => x.name).join(", ") || "(없음)"}`);
  return hit.id;
}

// 새 일정
function buildAdd(b: Task, etc: EtcType[]) {
  const kind = KIND[String(b.kind ?? "etc").trim()];
  if (!kind) throw new Bad("bad_kind", "kind는 assignment(과제) · exam(시험) · etc(기타 일정) · todo(할 일) 중 하나예요");
  const title = str(b.title ?? "", 200, "title");
  if (!title) throw new Bad("missing_title", "title(제목)이 필요해요");
  if (!isDate(b.date)) throw new Bad("bad_date", "date는 YYYY-MM-DD(한국 날짜) 형식이에요");
  const hasTime = b.time != null && b.time !== "";
  if (hasTime && !isTime(b.time)) throw new Bad("bad_time", "time은 HH:MM(24시간) 형식이에요");
  let allDay = b.allDay === true;
  if (b.allDay === false && !hasTime) throw new Bad("missing_time", "allDay가 false면 time이 필요해요");
  if (kind === "exam" && !hasTime) throw new Bad("missing_time", "시험은 time(시작 시각)이 필요해요");
  if (kind === "exam") allDay = false;
  if (!hasTime && b.allDay !== false && kind === "etc") allDay = true;         // 기타 일정은 시각이 없으면 종일
  const time = allDay ? "23:59" : hasTime ? b.time : "23:59";                  // 과제 · 할 일은 시각이 없으면 23:59 마감
  const due = allDay ? new Date(`${b.date}T23:59:59+09:00`).toISOString() : toIso(b.date, time);
  let endAt: string | null = null;
  if (b.endTime != null && b.endTime !== "" && !allDay) {
    if (!isTime(b.endTime)) throw new Bad("bad_endTime", "endTime은 HH:MM 형식이에요");
    if (kind === "assignment") throw new Bad("bad_endTime", "endTime은 과제에는 쓸 수 없어요 (시험 · 기타 일정 · 할 일에 쓸 수 있어요)");
    if (b.endTime <= time) throw new Bad("bad_endTime", "endTime은 time보다 늦어야 해요");
    endAt = toIso(b.date, b.endTime);
  }
  return {
    kind, title, due, endAt, allDay,
    etcType: kind === "etc" ? etcTypeId(b.etcType, etc) : null,
    subject: b.subject != null ? str(b.subject, 40, "subject") : "",
    memo: b.memo != null ? str(b.memo, 2000, "memo") : "",
    location: b.location != null ? str(b.location, 100, "location") : "",
    starred: b.starred === true, done: b.done === true,
  };
}

// 수정: 보낸 항목만 바꾼다
function buildUpdate(b: Task, cur: Task, etc: EtcType[]) {
  const out: Task = {};
  if (b.title !== undefined) { const t = str(b.title, 200, "title"); if (!t) throw new Bad("missing_title", "title은 비울 수 없어요"); out.title = t; }
  if (b.subject !== undefined) out.subject = str(b.subject ?? "", 40, "subject");
  if (b.memo !== undefined) out.memo = str(b.memo ?? "", 2000, "memo");
  if (b.location !== undefined) out.location = str(b.location ?? "", 100, "location");
  if (b.starred !== undefined) out.starred = b.starred === true;
  if (b.done !== undefined) out.done = b.done === true;
  if (b.etcType !== undefined) {
    if (cur.kind !== "etc" || cur.etcType === "todo") throw new Bad("bad_etcType", "기타 일정에만 etcType을 쓸 수 있어요");
    out.kind = "etc"; out.etcType = etcTypeId(b.etcType, etc);
  }
  if (["date", "time", "endTime", "allDay"].some((k) => b[k] !== undefined)) {
    const s = kst(cur.due);
    const date = b.date !== undefined ? b.date : s.date;
    if (!isDate(date)) throw new Bad("bad_date", "date는 YYYY-MM-DD 형식이에요");
    const timeGiven = b.time !== undefined && b.time !== null && b.time !== "";
    if (timeGiven && !isTime(b.time)) throw new Bad("bad_time", "time은 HH:MM 형식이에요");
    let allDay = b.allDay !== undefined ? b.allDay === true : timeGiven ? false : !!cur.allDay;
    if (cur.kind === "exam") allDay = false;
    const time = allDay ? "23:59" : timeGiven ? b.time : cur.allDay ? null : s.time;
    if (!allDay && !time) throw new Bad("missing_time", "종일을 풀려면 time이 필요해요");
    out.allDay = allDay;
    out.due = allDay ? new Date(`${date}T23:59:59+09:00`).toISOString() : toIso(date, time!);
    let endTime: string | null = null;
    if (!allDay) {
      if (b.endTime !== undefined) endTime = b.endTime === null || b.endTime === "" ? null : b.endTime;
      else if (cur.endAt) { const e = kst(cur.endAt); endTime = e.date === s.date ? e.time : null; }
    }
    if (endTime) {
      if (!isTime(endTime)) throw new Bad("bad_endTime", "endTime은 HH:MM 형식이에요");
      if (cur.kind === "assignment") throw new Bad("bad_endTime", "endTime은 과제에는 쓸 수 없어요 (시험 · 기타 일정 · 할 일에 쓸 수 있어요)");
      if (endTime <= time!) throw new Bad("bad_endTime", "endTime은 time보다 늦어야 해요");
      out.endAt = toIso(date, endTime);
    } else out.endAt = null;
  }
  if (!Object.keys(out).length) throw new Bad("nothing_to_update", "바꿀 항목이 없어요");
  return out;
}

const newId = () => Array.from(crypto.getRandomValues(new Uint8Array(9)), (n) => (n % 36).toString(36)).join("");

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: HEAD });
  try {
    const url = new URL(req.url);
    const key = url.searchParams.get("k") ?? (req.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "");
    if (!/^[A-Za-z0-9_-]{20,64}$/.test(key)) throw new Bad("invalid_key", "주소 열쇠가 맞지 않아요", 404);

    const supa = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
    const rpc = async (fn: string, args: Record<string, unknown>) => {
      const { data, error } = await supa.rpc(fn, args);
      if (error) {
        const m = error.message ?? "";
        if (m.includes("invalid_key")) throw new Bad("invalid_key", "주소 열쇠가 맞지 않아요", 404);
        if (m.includes("too_many_tasks")) throw new Bad("too_many_tasks", "일정이 500개까지라 더 추가할 수 없어요", 409);
        if (m.includes("not_found")) throw new Bad("not_found", "그 id의 일정이 없어요", 404);
        if (m.includes("exists")) throw new Bad("exists", "이미 있는 id예요", 409);
        console.error(fn, m);
        throw new Bad("server", "처리하지 못했어요", 500);
      }
      return data;
    };

    const today = kst(new Date().toISOString()).date;
    const all = async () => {
      const d = await rpc("dday_svc_ai_list", { p_key: key }) as { tasks: Task[]; etcTypes: EtcType[] };
      return { tasks: d.tasks ?? [], etc: (d.etcTypes ?? []) as EtcType[] };
    };

    if (req.method === "GET") {
      const from = url.searchParams.get("from") ?? addDays(today, -7);
      const to = url.searchParams.get("to") ?? addDays(today, 60);
      if (!isDate(from) || !isDate(to) || from > to) throw new Bad("bad_range", "from · to는 YYYY-MM-DD이고 from이 to보다 늦으면 안 돼요");
      const { tasks, etc } = await all();
      const list = tasks.map((t) => shape(t, etc)).filter((t) => t.date >= from && t.date <= to);
      return json({
        today, from, to, count: list.length, tasks: list.slice(0, 300), truncated: list.length > 300,
        etcTypes: etc.map((x) => x.name),
      });
    }

    if (req.method !== "POST" && req.method !== "PATCH" && req.method !== "DELETE") throw new Bad("method", "GET이나 POST로 불러 주세요", 405);
    const body: Task = await req.json().catch(() => ({}));
    if (body === null || typeof body !== "object") throw new Bad("bad_body", "JSON 본문이 필요해요");
    const action = String(body.action ?? (req.method === "DELETE" ? "delete" : req.method === "PATCH" ? "update" : "add"));
    const id = body.id ?? url.searchParams.get("id");

    if (action === "add") {
      const { etc } = await all();
      const t = buildAdd(body, etc);
      const made = await rpc("dday_svc_ai_upsert", {
        p_key: key, p_create: true,
        p_task: { id: newId(), kind: t.kind, etcType: t.etcType, title: t.title, subject: t.subject, due: t.due, endAt: t.endAt,
                  allDay: t.allDay, memo: t.memo, location: t.location, starred: t.starred, done: t.done },
      });
      return json({ ok: true, task: shape(made, etc) }, 201);
    }
    if (typeof id !== "string" || !id) throw new Bad("missing_id", "id가 필요해요 (일정 보기에서 확인)");

    if (action === "update") {
      const { tasks, etc } = await all();
      const cur = tasks.find((t) => t.id === id);
      if (!cur) throw new Bad("not_found", "그 id의 일정이 없어요", 404);
      const patch = buildUpdate(body, cur, etc);
      const made = await rpc("dday_svc_ai_upsert", { p_key: key, p_create: false, p_task: { id, ...patch } });
      return json({ ok: true, task: shape(made, etc) });
    }
    if (action === "delete") {
      const r = await rpc("dday_svc_ai_delete", { p_key: key, p_id: id });
      if (r === "not_found") throw new Bad("not_found", "그 id의 일정이 없어요", 404);
      if (r === "canvas") throw new Bad("canvas_task", "스마트캠퍼스에서 가져온 일정은 여기서 지울 수 없어요. 앱에서 지워 주세요", 403);
      return json({ ok: true, deleted: id });
    }
    throw new Bad("bad_action", "action은 add · update · delete 중 하나예요");
  } catch (e) {
    if (e instanceof Bad) return json({ error: e.code, message: e.message }, e.status);
    console.error(e);
    return json({ error: "server", message: "처리하지 못했어요" }, 500);
  }
});
