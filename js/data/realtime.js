/**
 * realtime.js — підписка Supabase Realtime на зміни таблиць.
 */

const partialTimers = {};

function schedulePartialRefresh(table) {
  clearTimeout(partialTimers[table]);
  partialTimers[table] = setTimeout(async () => {
    if (!sb) return;

    if (document.querySelector(".modal.show")) {
      notify("База оновилася іншим користувачем. Натисніть «Оновити» після завершення редагування");
      return;
    }

    const facTable = typeof FACILITIES_TABLE !== "undefined" ? FACILITIES_TABLE : "ps_port_facilities";

    try {
      if (table === "ports") {
        const [pRes, fRes] = await Promise.all([
          sb.from("ports").select("*").order("sort_order").order("id"),
          sb.from("v_port_facilities_analytics").select("*").order("port_id").order("code")
        ]);
        if (!pRes.error) state.ports = pRes.data;
        if (!fRes.error) state.facilities = fRes.data;
        populateFilters();
        renderDashboard();
        renderFacilities();
      } else if (table === "port_facilities" || table === facTable) {
        const fRes = await sb.from("v_port_facilities_analytics").select("*").order("port_id").order("code");
        if (!fRes.error) state.facilities = fRes.data;
        populateFilters();
        renderDashboard();
        renderFacilities();
      } else if (table === "inspections") {
        const [iResRaw, fRes] = await Promise.all([
          sb.from("inspections")
            .select(`*, ${facTable}(name, ports(port_name))`)
            .order("inspection_year", { ascending: false })
            .order("id", { ascending: false }),
          sb.from("v_port_facilities_analytics").select("*").order("port_id").order("code")
        ]);

        let iRes = iResRaw;
        if (iRes.error) {
          iRes = await sb.from("inspections")
            .select("*")
            .order("inspection_year", { ascending: false })
            .order("id", { ascending: false });
        }

        if (!fRes.error) state.facilities = fRes.data;
        if (!iRes.error) {
          const facByCode = new Map(state.facilities.map(f => [f.code, f]));
          const portById = new Map(state.ports.map(p => [p.id, p]));
          state.inspections = (iRes.data || []).map(ins => {
            const rel = ins[facTable] || ins.port_facilities;
            if (rel) return { ...ins, port_facilities: rel };
            const fac = facByCode.get(ins.facility_code);
            const p = fac ? portById.get(fac.port_id) : null;
            return {
              ...ins,
              port_facilities: fac
                ? { name: fac.name || "", ports: { port_name: fac.port_name || p?.port_name || "" } }
                : null
            };
          });
        }
        populateFilters();
        renderDashboard();
        renderFacilities();
        renderInspections();
        renderCalendar();
      } else if (table === "vessels_annual_stats") {
        const vRes = await sb.from("vessels_annual_stats")
          .select("*")
          .order("year", { ascending: false })
          .order("metric_order");
        if (!vRes.error) state.vessels = vRes.data;
        populateFilters();
        renderVessels();
      }
      idbCache.set("app_state", { ...state, savedAt: Date.now() });
      updateSyncLabels();
    } catch (_) { /* мережеві збої Realtime не показуємо як критичні */ }
  }, 600);
}

function setupRealtime() {
  if (!sb) return;
  const facTable = typeof FACILITIES_TABLE !== "undefined" ? FACILITIES_TABLE : "ps_port_facilities";
  if (realtimeChannel) {
    sb.removeChannel(realtimeChannel);
    realtimeChannel = null;
  }
  realtimeChannel = sb.channel("db-sync-partial")
    .on("postgres_changes", { event: "*", schema: "public", table: facTable },
      () => schedulePartialRefresh("port_facilities"))
    .on("postgres_changes", { event: "*", schema: "public", table: "inspections" },
      () => schedulePartialRefresh("inspections"))
    .on("postgres_changes", { event: "*", schema: "public", table: "ports" },
      () => schedulePartialRefresh("ports"))
    .on("postgres_changes", { event: "*", schema: "public", table: "vessels_annual_stats" },
      () => schedulePartialRefresh("vessels_annual_stats"))
    .subscribe();
}
