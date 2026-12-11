/**
 * loader.js — завантаження даних із Supabase та оновлення UI.
 */

function getFacilitiesTableName() {
  return typeof FACILITIES_TABLE !== "undefined" ? FACILITIES_TABLE : "ps_port_facilities";
}

function updateSyncLabels(fromCacheAt = null) {
  const syncEl = document.getElementById("lastSyncBadge");
  if (syncEl) {
    syncEl.textContent = fromCacheAt
      ? "Кеш: " + new Date(fromCacheAt).toLocaleTimeString("uk-UA", { hour: "2-digit", minute: "2-digit" })
      : "Оновлено: " + new Date().toLocaleTimeString("uk-UA", { hour: "2-digit", minute: "2-digit", second: "2-digit" });
  }
  const prtEl = document.getElementById("printDateLabel");
  if (prtEl) prtEl.textContent = new Date().toLocaleString("uk-UA");
}

async function selectRaw(queryBuilder) {
  try {
    const res = await queryBuilder;
    if (res.error) {
      console.warn("safeSelect:", res.error.message || res.error);
      return { data: [], error: res.error };
    }
    return { data: res.data || [], error: null };
  } catch (e) {
    console.warn("safeSelect exception:", e);
    return { data: [], error: e };
  }
}

async function safeSelect(queryBuilder) {
  const res = await selectRaw(queryBuilder);
  return res.data;
}

function applyAllDataToUi() {
  const validCodes = new Set(state.facilities.map(f => f.code));
  selectedFacCodes = new Set([...selectedFacCodes].filter(c => validCodes.has(c)));
  populateFilters();
  restoreFilters();
  restoreInspFilters();
  restoreVesselsPrefs();
  restoreCalPrefs();
  renderDashboard();
  renderFacilities();
  renderInspections();
  renderCalendar();
  if (typeof renderConventionVessels === "function") renderConventionVessels();
  if (typeof renderVesselInspections === "function") renderVesselInspections();
  if (typeof renderVessels === "function") renderVessels();
}

async function loadAll(silent = false) {
  if (!sb) return;
  hideAlert();
  if (!silent) setLoading(true, "Завантаження даних…");

  const scrollIds = [
    "alertsWrap", "riskWrap", "facilitiesWrap", "inspectionsWrap",
    "vesselsWrap", "convVesselsWrap", "vesselInspWrap"
  ];
  const saved = scrollIds.map(id => {
    const el = document.getElementById(id);
    return { id, top: el ? el.scrollTop : 0, left: el ? el.scrollLeft : 0 };
  });
  const winY = window.scrollY;
  const facTable = getFacilitiesTableName();

  try {
    const [portsRes, facRes, inspRes, vesselsRes, cvRes, viRes] = await Promise.all([
      selectRaw(sb.from("ports").select("*").order("sort_order").order("id")),
      selectRaw(sb.from("v_port_facilities_analytics").select("*").order("port_id").order("code")),
      selectRaw(sb.from("inspections").select(`*, ${facTable}(name, ports(port_name))`).order("inspection_year", { ascending: false }).order("id", { ascending: false })),
      selectRaw(sb.from("vessels_annual_stats").select("*").order("year", { ascending: false }).order("metric_order")),
      selectRaw(sb.from("convention_vessels").select("*").order("name")),
      selectRaw(sb.from("vessel_inspections").select("*").order("inspection_date", { ascending: false }).order("id", { ascending: false }))
    ]);

    const ports = portsRes.data;
    const facilities = facRes.data;
    const portById = new Map(ports.map(p => [p.id, p]));
    const facByCode = new Map(facilities.map(f => [f.code, f]));

    const normalizeInspection = ins => {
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
    };

    let inspections = inspRes.data.map(normalizeInspection);
    if (inspRes.error) {
      const fbInsp = await selectRaw(sb.from("inspections").select("*").order("inspection_year", { ascending: false }).order("id", { ascending: false }));
      if (!fbInsp.error) inspections = fbInsp.data.map(normalizeInspection);
    }

    state.ports = ports;
    state.facilities = facilities;
    state.inspections = inspections;
    state.vessels = vesselsRes.data;
    state.conventionVessels = cvRes.data;
    state.vesselInspections = viRes.data;
    lastLoadTime = Date.now();
    idbCache.set("app_state", { ...state, savedAt: lastLoadTime });
    applyAllDataToUi();
    updateSyncLabels();

    requestAnimationFrame(() => {
      saved.forEach(s => {
        const el = document.getElementById(s.id);
        if (el) { el.scrollTop = s.top; el.scrollLeft = s.left; }
      });
      window.scrollTo(0, winY);
    });
  } catch (err) {
    showAlert("Помилка: " + (err.message || JSON.stringify(err)), "danger");
  } finally {
    if (!silent) setLoading(false);
  }
}
