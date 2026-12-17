-- =====================================================================
-- DATASET GABUNGAN TABULAR + TEKS RADIOLOGI
-- KLASIFIKASI TIPE TUMOR OTAK (jinak / primer ganas / metastasis)
-- Sumber : MIMIC-IV 3.1 (hosp, icu, derived) + MIMIC-IV-Note (radiology)
-- Unit   : 1 baris = 1 pasien (admisi tumor otak PERTAMA pasien tsb),
--          ditautkan lewat subject_id + hadm_id.
--          Fitur tabular, fitur rad_*, dan kolom teks berasal dari SATU laporan
--          CT/MRI kepala yang sama, dan semuanya PRA-OPERASI.
--
-- Posisi model dalam alur klinis (PNPK Tumor Otak Kemenkes & NICE):
--   keluhan -> anamnesis & pem. neurologis -> CT/MRI -> [MODEL] -> evaluasi
--   Sp.N/Sp.BS -> biopsi/operasi -> PA +/- molekuler -> diagnosis -> terapi
-- Jadi fitur HANYA boleh berisi informasi yang tersedia sebelum biopsi/operasi.
--
-- Fitur = Skenario B (setelah CT/MRI, sebelum biopsi/operasi):
--   Klinis    : usia, jenis_kelamin, masuk_lewat_igd, n_admisi_sebelumnya,
--               masuk_icu_48jam, kom_*, gj_*, jumlah_gejala, riwayat_*, lab, vital, gcs
--   Radiologi : rad_*, lok_*, gj_edema_serebri, gj_kompresi_otak, gj_hidrosefalus
--   Teks radiologi MIMIC-IV-Note (untuk TF-IDF): teks_findings_masked
--   Hanya untuk ablasi (non-klinis): ras_kelompok, asuransi, status_pernikahan
--   BUKAN fitur (validasi label saja): val_konfirmasi_jaringan
--   BUKAN fitur (mencerminkan rencana operasi): tipe_admisi, lokasi_admisi
--   teks_findings  = teks tanpa penyamaran (eksperimen pembanding saja, BUKAN fitur utama)
--   teks_laporan_lengkap = untuk validasi label & analisis kesalahan, BUKAN fitur
--   rad_note_id, rad_charttime = identitas laporan, BUKAN fitur
--   Label: label / label_id
--
-- Catatan: ganti `physionet-data` bila memakai salinan di project sendiri
-- =====================================================================

WITH
-- ---------------------------------------------------------------------
-- 1. LABEL dari kode ICD di admisi yang sama
--    Primer ganas : C71 / 191
--    Primer jinak : D32 (kec. D32.1), D33 (kec. D33.4), D35.2-D35.4 /
--                   225 (kec. 225.3, 225.4), 227.3, 227.4  -- spinal dikeluarkan
--    Metastasis   : C79.31, C79.32 / 198.3, 198.4
-- ---------------------------------------------------------------------
dx AS (
  SELECT subject_id, hadm_id, icd_version AS v, icd_code AS c
  FROM `physionet-data.mimiciv_3_1_hosp.diagnoses_icd`
),
label_adm AS (
  SELECT
    subject_id, hadm_id,
    MAX(IF((v=10 AND STARTS_WITH(c,'C71')) OR (v=9 AND STARTS_WITH(c,'191')), 1, 0)) AS is_ganas,
    -- tanpa tumor spinal (D32.1, D33.4 / 225.3, 225.4): bukan tumor otak
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^(D32[09]|D33[0-379]|D35[234])'))
        OR (v=9  AND REGEXP_CONTAINS(c, r'^(225[01289]|227[34])')), 1, 0))            AS is_jinak,
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^(C7931|C7932)'))
        OR (v=9  AND REGEXP_CONTAINS(c, r'^(1983|1984)')), 1, 0))                     AS is_meta
  FROM dx
  GROUP BY subject_id, hadm_id
),

-- ---------------------------------------------------------------------
-- 2. KOHORT: hanya admisi dengan TEPAT SATU label (yang ambigu dibuang),
--    ambil admisi tumor otak pertama tiap pasien.
--    t0 = waktu masuk IGD (bila lewat IGD), jika tidak = admittime.
-- ---------------------------------------------------------------------
kohort AS (
  SELECT
    l.subject_id, l.hadm_id, a.admittime, a.dischtime,
    COALESCE(a.edregtime, a.admittime) AS t0,
    CASE WHEN l.is_jinak = 1 THEN 'jinak'
         WHEN l.is_ganas = 1 THEN 'primer_ganas'
         ELSE 'metastasis' END AS label
  FROM label_adm l
  JOIN `physionet-data.mimiciv_3_1_hosp.admissions` a USING (hadm_id)
  WHERE l.is_ganas + l.is_jinak + l.is_meta = 1
  QUALIFY ROW_NUMBER() OVER (PARTITION BY l.subject_id ORDER BY a.admittime) = 1
),

-- ---------------------------------------------------------------------
-- 3. TINDAKAN BIOPSI/OPERASI pertama pada admisi tsb.
--    Dipakai untuk (a) memotong data radiologi agar hanya PRA-operasi,
--    (b) flag validasi label (konfirmasi jaringan). TIDAK dipakai sebagai fitur.
--    ICD-10-PCS: 00B (eksisi SSP), 00C (ekstirpasi SSP), 00T (reseksi SSP),
--                0GB0/0GT0 (eksisi/reseksi hipofisis)
--    ICD-9     : 01.0-01.5 (kraniotomi, biopsi & eksisi otak/meninges), 07.6 (hipofisektomi)
-- ---------------------------------------------------------------------
operasi_pertama AS (
  SELECT k.hadm_id, MIN(p.chartdate) AS tgl_operasi
  FROM kohort k
  JOIN `physionet-data.mimiciv_3_1_hosp.procedures_icd` p USING (hadm_id)
  WHERE (p.icd_version = 10 AND REGEXP_CONTAINS(p.icd_code, r'^(00B|00C|00T|0GB0|0GT0)'))
     OR (p.icd_version = 9  AND REGEXP_CONTAINS(p.icd_code, r'^(01[0-5]|076)'))
  GROUP BY k.hadm_id
),

-- ---------------------------------------------------------------------
-- 4. DEMOGRAFI & ADMISI (tahap 1: pasien datang)
-- ---------------------------------------------------------------------
demografi AS (
  SELECT
    k.hadm_id,
    p.gender AS jenis_kelamin,
    p.anchor_age + EXTRACT(YEAR FROM k.admittime) - p.anchor_year AS usia,
    a.admission_type     AS tipe_admisi,
    a.admission_location AS lokasi_admisi,
    a.insurance          AS asuransi,
    a.marital_status     AS status_pernikahan,
    CASE
      WHEN a.race LIKE 'WHITE%'                    THEN 'white'
      WHEN a.race LIKE 'BLACK%'                    THEN 'black'
      WHEN a.race LIKE 'HISPANIC%' OR a.race LIKE 'SOUTH AMERICAN' THEN 'hispanic'
      WHEN a.race LIKE 'ASIAN%'                    THEN 'asian'
      WHEN a.race IN ('UNKNOWN','UNABLE TO OBTAIN','PATIENT DECLINED TO ANSWER') THEN 'unknown'
      ELSE 'other'
    END AS ras_kelompok,
    IF(a.edregtime IS NOT NULL, 1, 0) AS masuk_lewat_igd,
    (SELECT COUNT(*) FROM `physionet-data.mimiciv_3_1_hosp.admissions` a2
      WHERE a2.subject_id = k.subject_id AND a2.admittime < k.admittime) AS n_admisi_sebelumnya
  FROM kohort k
  JOIN `physionet-data.mimiciv_3_1_hosp.admissions` a USING (hadm_id)
  JOIN `physionet-data.mimiciv_3_1_hosp.patients`  p ON p.subject_id = k.subject_id
),

-- batas pra-operasi: semua pengukuran harus SEBELUM tanggal biopsi/operasi pertama
--   (ICU pasca-kraniotomi, lab & vital pasca-operasi = informasi SETELAH titik prediksi)
batas AS (
  SELECT k.hadm_id, k.t0,
         LEAST(DATETIME_ADD(k.t0, INTERVAL 48 HOUR),
               IFNULL(DATETIME(o.tgl_operasi), DATETIME '9999-12-31 00:00:00')) AS t_akhir
  FROM kohort k
  LEFT JOIN operasi_pertama o USING (hadm_id)
),

icu48 AS (
  SELECT k.hadm_id,
         MAX(IF(i.intime < b.t_akhir, 1, 0)) AS masuk_icu_48jam   -- ICU dalam 48 jam DAN sebelum operasi
  FROM kohort k
  JOIN batas b USING (hadm_id)
  LEFT JOIN `physionet-data.mimiciv_3_1_icu.icustays` i USING (hadm_id)
  GROUP BY k.hadm_id
),

-- ---------------------------------------------------------------------
-- 5. KOMORBIDITAS, GEJALA, PEMERIKSAAN NEUROLOGIS (tahap 2: anamnesis & pem. fisik)
--    Dari ICD admisi yang sama.
-- ---------------------------------------------------------------------
dx_flag AS (
  SELECT
    k.hadm_id,
    -- komorbiditas & faktor risiko
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^I1[0-6]'))        OR (v=9 AND REGEXP_CONTAINS(c, r'^40[1-5]')), 1, 0))       AS kom_hipertensi,
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^E(0[89]|1[0-3])')) OR (v=9 AND REGEXP_CONTAINS(c, r'^250')), 1, 0))          AS kom_diabetes,
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^I50'))             OR (v=9 AND REGEXP_CONTAINS(c, r'^428')), 1, 0))          AS kom_gagal_jantung,
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^I2[0-5]'))         OR (v=9 AND REGEXP_CONTAINS(c, r'^41[0-4]')), 1, 0))      AS kom_jantung_koroner,
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^N18'))             OR (v=9 AND REGEXP_CONTAINS(c, r'^585')), 1, 0))          AS kom_ginjal_kronik,
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^J44'))             OR (v=9 AND REGEXP_CONTAINS(c, r'^(491|492|496)')), 1, 0)) AS kom_ppok,
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^K7[0-7]'))         OR (v=9 AND REGEXP_CONTAINS(c, r'^571')), 1, 0))          AS kom_penyakit_hati,
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^I6[0-9]'))         OR (v=9 AND REGEXP_CONTAINS(c, r'^43[0-8]')), 1, 0))      AS kom_serebrovaskular,
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^E66'))             OR (v=9 AND REGEXP_CONTAINS(c, r'^2780')), 1, 0))         AS kom_obesitas,
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^(F17|Z87891|Z720)')) OR (v=9 AND REGEXP_CONTAINS(c, r'^(3051|V1582)')), 1, 0)) AS kom_merokok,
    -- gejala (anamnesis)
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^(R51|G44)'))       OR (v=9 AND REGEXP_CONTAINS(c, r'^(7840|3399)')), 1, 0))  AS gj_sakit_kepala,
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^R11'))             OR (v=9 AND REGEXP_CONTAINS(c, r'^7870')), 1, 0))         AS gj_mual_muntah,
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^(R56|G40)'))       OR (v=9 AND REGEXP_CONTAINS(c, r'^(7803|345)')), 1, 0))   AS gj_kejang,
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^(R41|F0[1-9])'))   OR (v=9 AND REGEXP_CONTAINS(c, r'^(78093|78097|294)')), 1, 0)) AS gj_gangguan_kognitif,
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^(R26|R27|R42)'))   OR (v=9 AND REGEXP_CONTAINS(c, r'^(7812|7813|7804)')), 1, 0)) AS gj_gangguan_keseimbangan,
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^R47'))             OR (v=9 AND REGEXP_CONTAINS(c, r'^(7843|7845)')), 1, 0))  AS gj_gangguan_bicara,
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^(H53|H54)'))       OR (v=9 AND REGEXP_CONTAINS(c, r'^(368|369)')), 1, 0))    AS gj_gangguan_penglihatan,
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^R40'))             OR (v=9 AND REGEXP_CONTAINS(c, r'^7800')), 1, 0))         AS gj_perubahan_kesadaran,
    -- pemeriksaan neurologis
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^G81'))             OR (v=9 AND REGEXP_CONTAINS(c, r'^342')), 1, 0))          AS gj_hemiparesis,
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^R20'))             OR (v=9 AND REGEXP_CONTAINS(c, r'^7820')), 1, 0))         AS gj_defisit_sensorik,
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^G5[0-3]'))         OR (v=9 AND REGEXP_CONTAINS(c, r'^35[0-2]')), 1, 0))      AS gj_gangguan_saraf_kranial,
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^H471'))            OR (v=9 AND REGEXP_CONTAINS(c, r'^3770')), 1, 0))         AS gj_papiledema,
    -- temuan yang umumnya diketahui dari imaging
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^G936'))            OR (v=9 AND REGEXP_CONTAINS(c, r'^3485')), 1, 0))         AS gj_edema_serebri,
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^G935'))            OR (v=9 AND REGEXP_CONTAINS(c, r'^3484')), 1, 0))         AS gj_kompresi_otak,
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^G91'))             OR (v=9 AND REGEXP_CONTAINS(c, r'^(3313|3314|3315)')), 1, 0)) AS gj_hidrosefalus,
    -- riwayat kanker keluarga
    MAX(IF((v=10 AND STARTS_WITH(c,'Z80'))                    OR (v=9 AND STARTS_WITH(c,'V16')), 1, 0))                 AS riwayat_kanker_keluarga,
    -- riwayat kanker pribadi yang dicatat sebagai "riwayat" (Z85 / V10) di admisi ini
    MAX(IF((v=10 AND STARTS_WITH(c,'Z8511'))  OR (v=9 AND STARTS_WITH(c,'V1011')), 1, 0))                        AS hx_paru_z,
    MAX(IF((v=10 AND STARTS_WITH(c,'Z853'))   OR (v=9 AND STARTS_WITH(c,'V103')), 1, 0))                         AS hx_payudara_z,
    MAX(IF((v=10 AND STARTS_WITH(c,'Z85820')) OR (v=9 AND STARTS_WITH(c,'V1082')), 1, 0))                        AS hx_melanoma_z,
    MAX(IF((v=10 AND STARTS_WITH(c,'Z85528')) OR (v=9 AND STARTS_WITH(c,'V1052')), 1, 0))                        AS hx_ginjal_z,
    MAX(IF((v=10 AND REGEXP_CONTAINS(c, r'^Z850[34]')) OR (v=9 AND REGEXP_CONTAINS(c, r'^V100[56]')), 1, 0))    AS hx_kolorektal_z,
    MAX(IF((v=10 AND STARTS_WITH(c,'Z85') AND NOT STARTS_WITH(c,'Z8584'))     -- tanpa riwayat tumor ganas otak/SSP (bocor ke label)
        OR (v=9 AND STARTS_WITH(c,'V10') AND NOT STARTS_WITH(c,'V1085')), 1, 0))                         AS hx_apapun_z
  FROM kohort k
  JOIN dx USING (hadm_id)
  GROUP BY k.hadm_id
),

-- ---------------------------------------------------------------------
-- 6. RIWAYAT KANKER dari ADMISI SEBELUMNYA (setara anamnesis riwayat penyakit)
--    Kode kanker aktif di admisi yang SAMA tidak dipakai: bocor ke label.
-- ---------------------------------------------------------------------
riwayat_prev AS (
  SELECT
    k.hadm_id,
    MAX(IF((d.v=10 AND STARTS_WITH(d.c,'C34')) OR (d.v=9 AND STARTS_WITH(d.c,'162')), 1, 0))                     AS hx_paru_prev,
    MAX(IF((d.v=10 AND STARTS_WITH(d.c,'C50')) OR (d.v=9 AND REGEXP_CONTAINS(d.c, r'^17[45]')), 1, 0))           AS hx_payudara_prev,
    MAX(IF((d.v=10 AND STARTS_WITH(d.c,'C43')) OR (d.v=9 AND STARTS_WITH(d.c,'172')), 1, 0))                     AS hx_melanoma_prev,
    MAX(IF((d.v=10 AND STARTS_WITH(d.c,'C64')) OR (d.v=9 AND STARTS_WITH(d.c,'1890')), 1, 0))                    AS hx_ginjal_prev,
    MAX(IF((d.v=10 AND REGEXP_CONTAINS(d.c, r'^(C18|C19|C20)')) OR (d.v=9 AND REGEXP_CONTAINS(d.c, r'^15[34]')), 1, 0)) AS hx_kolorektal_prev,
    MAX(IF((d.v=10 AND STARTS_WITH(d.c,'C') AND NOT REGEXP_CONTAINS(d.c, r'^C7[0-2]'))
        OR (d.v=9 AND REGEXP_CONTAINS(d.c, r'^(1[4-9]\d|20[0-8])') AND NOT REGEXP_CONTAINS(d.c, r'^19[12]')), 1, 0)) AS hx_kanker_apapun_prev
  FROM kohort k
  JOIN `physionet-data.mimiciv_3_1_hosp.admissions` a
    ON a.subject_id = k.subject_id AND a.admittime < k.admittime
  JOIN dx d ON d.hadm_id = a.hadm_id
  GROUP BY k.hadm_id
),

-- ---------------------------------------------------------------------
-- 7. LABORATORIUM: 7 hari sebelum t0 s/d 48 jam setelah t0, selalu sebelum operasi
--    Verifikasi itemid: SELECT itemid, label FROM mimiciv_3_1_hosp.d_labitems WHERE itemid IN (...)
-- ---------------------------------------------------------------------
lab_item AS (
  SELECT * FROM UNNEST([
    STRUCT(51222 AS itemid, 'hemoglobin' AS nama), (51221,'hematokrit'),
    (51301,'leukosit'), (51300,'leukosit'), (51265,'trombosit'),
    (51256,'neutrofil'), (51244,'limfosit'),
    (50983,'natrium'), (50971,'kalium'), (50902,'klorida'), (50882,'bikarbonat'),
    (50893,'kalsium'), (50960,'magnesium'), (50970,'fosfat'),
    (50931,'glukosa'), (51006,'bun'), (50912,'kreatinin'),
    (50862,'albumin'), (50861,'alt'), (50878,'ast'), (50863,'alp'),
    (50885,'bilirubin'), (50954,'ldh'),
    (51237,'inr'), (51274,'pt'), (51275,'ptt')
  ])
),
lab_raw AS (
  SELECT k.hadm_id, li.nama, le.valuenum
  FROM kohort k
  JOIN batas b USING (hadm_id)
  JOIN `physionet-data.mimiciv_3_1_hosp.labevents` le
    ON le.subject_id = k.subject_id
   -- 7 hari sebelum datang (lab pra-admisi/rawat jalan) s/d 48 jam, dan selalu sebelum operasi
   AND le.charttime >= DATETIME_SUB(k.t0, INTERVAL 7 DAY)
   AND le.charttime <  b.t_akhir
  JOIN lab_item li USING (itemid)
  WHERE le.valuenum IS NOT NULL
),
lab AS (
  SELECT * FROM lab_raw
  PIVOT (MIN(valuenum) AS min, MAX(valuenum) AS max, AVG(valuenum) AS mean
         FOR nama IN ('hemoglobin','hematokrit','leukosit','trombosit','neutrofil','limfosit',
                      'natrium','kalium','klorida','bikarbonat','kalsium','magnesium','fosfat',
                      'glukosa','bun','kreatinin','albumin','alt','ast','alp','bilirubin','ldh',
                      'inr','pt','ptt'))
),

-- ---------------------------------------------------------------------
-- 8. TANDA VITAL & GCS (pemeriksaan fisik/neurologis; hanya tercatat untuk pasien ICU)
-- ---------------------------------------------------------------------
vital AS (
  SELECT
    k.hadm_id,
    MIN(v.heart_rate) AS min_detak_jantung, MAX(v.heart_rate) AS max_detak_jantung, AVG(v.heart_rate) AS mean_detak_jantung,
    MIN(v.sbp)        AS min_sistolik,      MAX(v.sbp)        AS max_sistolik,      AVG(v.sbp)        AS mean_sistolik,
    MIN(v.dbp)        AS min_diastolik,     MAX(v.dbp)        AS max_diastolik,     AVG(v.dbp)        AS mean_diastolik,
    MIN(v.resp_rate)  AS min_laju_napas,    MAX(v.resp_rate)  AS max_laju_napas,    AVG(v.resp_rate)  AS mean_laju_napas,
    MIN(v.spo2)       AS min_spo2,          MAX(v.spo2)       AS max_spo2,          AVG(v.spo2)       AS mean_spo2,
    MIN(v.temperature) AS min_suhu,         MAX(v.temperature) AS max_suhu,         AVG(v.temperature) AS mean_suhu
  FROM kohort k
  JOIN `physionet-data.mimiciv_3_1_icu.icustays` i USING (hadm_id)
  JOIN batas b ON b.hadm_id = k.hadm_id
  JOIN `physionet-data.mimiciv_3_1_derived.vitalsign` v
    ON v.stay_id = i.stay_id
   AND v.charttime >= k.t0 AND v.charttime < b.t_akhir   -- 48 jam pertama & sebelum operasi
  GROUP BY k.hadm_id
),
gcs AS (
  SELECT
    k.hadm_id,
    MIN(g.gcs_eyes)   AS min_gcs_mata,    MAX(g.gcs_eyes)   AS max_gcs_mata,    AVG(g.gcs_eyes)   AS mean_gcs_mata,
    MIN(g.gcs_verbal) AS min_gcs_verbal,  MAX(g.gcs_verbal) AS max_gcs_verbal,  AVG(g.gcs_verbal) AS mean_gcs_verbal,
    MIN(g.gcs_motor)  AS min_gcs_motorik, MAX(g.gcs_motor)  AS max_gcs_motorik, AVG(g.gcs_motor)  AS mean_gcs_motorik
  FROM kohort k
  JOIN `physionet-data.mimiciv_3_1_icu.icustays` i USING (hadm_id)
  JOIN batas b ON b.hadm_id = k.hadm_id
  JOIN `physionet-data.mimiciv_3_1_derived.gcs` g
    ON g.stay_id = i.stay_id
   AND g.charttime >= k.t0 AND g.charttime < b.t_akhir   -- 48 jam pertama & sebelum operasi
  GROUP BY k.hadm_id
),

-- ---------------------------------------------------------------------
-- 9. RADIOLOGI (tahap 3: CT/MRI) -- HANYA PRA-OPERASI
--    Jendela : 90 hari sebelum admisi s/d SEBELUM tanggal operasi pertama
--              (atau s/d pulang bila tidak dioperasi)
--    Dibuang : laporan yang menyebut kondisi pasca-operasi
--    Prioritas: MR kontras -> MR non-kontras -> CT -> paling awal
--    Hanya bagian FINDINGS (INDICATION & IMPRESSION sering menyebut diagnosis)
-- ---------------------------------------------------------------------
rad_kandidat AS (
  SELECT
    k.hadm_id, r.note_id, r.charttime, r.text AS laporan_lengkap, d.field_value AS exam_name,
    CASE d.field_value
      WHEN 'MR HEAD W & W/O CONTRAST' THEN 1
      WHEN 'MR HEAD W/O CONTRAST'     THEN 2
      WHEN 'CT HEAD W/O CONTRAST'     THEN 3
    END AS prioritas,
    REGEXP_CONTAINS(LOWER(r.text),
      r'resection (cavity|bed)|surgical (cavity|bed)|post-?operative|post-?surgical|craniotomy|craniectomy|burr hole|biopsy tract|(status post|s/p)\s+(\w+\s+)?(resection|biopsy)') AS pasca_operasi,
    NULLIF(TRIM(LOWER(REGEXP_EXTRACT(r.text, r'(?is)findings:(.*?)(?:impression:|$)'))), '') AS findings
  FROM kohort k
  LEFT JOIN operasi_pertama o ON o.hadm_id = k.hadm_id
  JOIN `physionet-data.mimiciv_note.radiology` r
    ON r.subject_id = k.subject_id
   AND r.charttime BETWEEN DATETIME_SUB(k.admittime, INTERVAL 90 DAY) AND k.dischtime
  JOIN `physionet-data.mimiciv_note.radiology_detail` d
    ON d.note_id = r.note_id AND d.field_name = 'exam_name'
  WHERE d.field_value IN ('MR HEAD W & W/O CONTRAST', 'MR HEAD W/O CONTRAST', 'CT HEAD W/O CONTRAST')
    AND (o.tgl_operasi IS NULL OR DATE(r.charttime) < o.tgl_operasi)
),
rad_terpilih AS (
  SELECT * FROM rad_kandidat
  WHERE findings IS NOT NULL AND NOT pasca_operasi
  QUALIFY ROW_NUMBER() OVER (PARTITION BY hadm_id ORDER BY prioritas, charttime) = 1
),
-- pecah per kalimat; kalimat bernegasi ("no midline shift") tidak dihitung
rad_kalimat AS (
  SELECT hadm_id, kal,
         REGEXP_CONTAINS(kal, r'\b(no|without|negative for|not seen|no evidence of)\b') AS negasi
  FROM rad_terpilih, UNNEST(REGEXP_EXTRACT_ALL(findings, r'[^.]+')) AS kal
),
rad_fitur AS (
  SELECT
    hadm_id,
    -- jumlah lesi
    CAST(LOGICAL_OR(NOT negasi AND REGEXP_CONTAINS(kal, r'multiple|numerous|several')
                    AND REGEXP_CONTAINS(kal, r'lesion|mass|foci|nodule')) AS INT64)             AS rad_lesi_multipel,
    -- intra/extra-aksial
    CAST(LOGICAL_OR(NOT negasi AND REGEXP_CONTAINS(kal, r'extra-?axial|dural[- ]based|dural tail')) AS INT64) AS rad_extra_aksial,
    CAST(LOGICAL_OR(NOT negasi AND REGEXP_CONTAINS(kal, r'intra-?axial|parenchymal (mass|lesion)')) AS INT64) AS rad_intra_aksial,
    -- bentuk/batas lesi
    CAST(LOGICAL_OR(NOT negasi AND REGEXP_CONTAINS(kal, r'well[- ](circumscribed|defined|demarcated)|sharply (marginated|defined)')) AS INT64) AS rad_batas_tegas,
    CAST(LOGICAL_OR(NOT negasi AND REGEXP_CONTAINS(kal, r'ill[- ]defined|poorly (defined|circumscribed)|irregular|lobulated')) AS INT64)       AS rad_batas_tidak_tegas,
    -- karakter lesi
    CAST(LOGICAL_OR(NOT negasi AND REGEXP_CONTAINS(kal, r'enhanc')) AS INT64)                       AS rad_enhancement,
    CAST(LOGICAL_OR(NOT negasi AND REGEXP_CONTAINS(kal, r'(ring|rim|peripheral(ly)?)[- ]enhanc')) AS INT64) AS rad_ring_enhancement,
    CAST(LOGICAL_OR(NOT negasi AND REGEXP_CONTAINS(kal, r'necro')) AS INT64)                        AS rad_nekrosis,
    CAST(LOGICAL_OR(NOT negasi AND REGEXP_CONTAINS(kal, r'hemorrhag|blood products')) AS INT64)     AS rad_perdarahan,
    CAST(LOGICAL_OR(NOT negasi AND REGEXP_CONTAINS(kal, r'edema')) AS INT64)                        AS rad_edema,
    CAST(LOGICAL_OR(NOT negasi AND REGEXP_CONTAINS(kal, r'mass effect|effacement')) AS INT64)       AS rad_efek_massa,
    CAST(LOGICAL_OR(NOT negasi AND REGEXP_CONTAINS(kal, r'midline shift|shift of (the )?midline|subfalcine herniation')) AS INT64) AS rad_midline_shift,
    CAST(LOGICAL_OR(NOT negasi AND REGEXP_CONTAINS(kal, r'hydroceph|ventriculomegaly')) AS INT64)  AS rad_hidrosefalus,
    CAST(LOGICAL_OR(NOT negasi AND REGEXP_CONTAINS(kal, r'infiltrat')) AS INT64)                    AS rad_infiltrasi,
    -- lokasi
    CAST(LOGICAL_OR(REGEXP_CONTAINS(kal, r'frontal'))   AS INT64) AS lok_frontal,
    CAST(LOGICAL_OR(REGEXP_CONTAINS(kal, r'parietal'))  AS INT64) AS lok_parietal,
    CAST(LOGICAL_OR(REGEXP_CONTAINS(kal, r'temporal'))  AS INT64) AS lok_temporal,
    CAST(LOGICAL_OR(REGEXP_CONTAINS(kal, r'occipital')) AS INT64) AS lok_oksipital,
    CAST(LOGICAL_OR(REGEXP_CONTAINS(kal, r'cerebell|brainstem|pons|medulla|fourth ventricle')) AS INT64) AS lok_infratentorial,
    CAST(LOGICAL_OR(REGEXP_CONTAINS(kal, r'sellar|sella'))  AS INT64) AS lok_sellar
  FROM rad_kalimat
  GROUP BY hadm_id
),
-- ukuran terbesar yang disebut (cm; mm dikonversi); nilai > 15 cm dianggap salah ekstrak
rad_ukuran AS (
  SELECT hadm_id, MAX(ukuran_cm) AS rad_ukuran_maks_cm
  FROM (
    SELECT hadm_id,
           IF(REGEXP_EXTRACT(m, r'(cm|mm)') = 'mm', 0.1, 1.0)
             * CAST(REGEXP_EXTRACT(m, r'\d+(?:\.\d+)?') AS FLOAT64) AS ukuran_cm
    FROM rad_terpilih,
         UNNEST(REGEXP_EXTRACT_ALL(findings, r'\d+(?:\.\d+)?\s*(?:cm|mm)\b')) AS m
  )
  WHERE ukuran_cm BETWEEN 0.1 AND 15
  GROUP BY hadm_id
)

-- ---------------------------------------------------------------------
-- 10. GABUNG SEMUA
-- ---------------------------------------------------------------------
SELECT
  k.subject_id, k.hadm_id,

  -- Demografi & admisi
  dm.* EXCEPT (hadm_id),
  IFNULL(icu.masuk_icu_48jam, 0) AS masuk_icu_48jam,

  -- Komorbid, gejala, pemeriksaan neurologis
  f.* EXCEPT (hadm_id, hx_paru_z, hx_payudara_z, hx_melanoma_z, hx_ginjal_z, hx_kolorektal_z, hx_apapun_z),
  (f.gj_sakit_kepala + f.gj_mual_muntah + f.gj_kejang + f.gj_gangguan_kognitif
   + f.gj_gangguan_keseimbangan + f.gj_gangguan_bicara + f.gj_gangguan_penglihatan
   + f.gj_perubahan_kesadaran + f.gj_hemiparesis + f.gj_defisit_sensorik
   + f.gj_gangguan_saraf_kranial + f.gj_papiledema) AS jumlah_gejala,  -- tanpa temuan imaging

  -- Riwayat kanker pribadi = admisi sebelumnya ATAU tercatat sebagai riwayat (Z85/V10)
  GREATEST(IFNULL(rp.hx_paru_prev,0),          f.hx_paru_z)       AS riwayat_ca_paru,
  GREATEST(IFNULL(rp.hx_payudara_prev,0),      f.hx_payudara_z)   AS riwayat_ca_payudara,
  GREATEST(IFNULL(rp.hx_melanoma_prev,0),      f.hx_melanoma_z)   AS riwayat_melanoma,
  GREATEST(IFNULL(rp.hx_ginjal_prev,0),        f.hx_ginjal_z)     AS riwayat_ca_ginjal,
  GREATEST(IFNULL(rp.hx_kolorektal_prev,0),    f.hx_kolorektal_z) AS riwayat_ca_kolorektal,
  GREATEST(IFNULL(rp.hx_kanker_apapun_prev,0), f.hx_apapun_z)     AS riwayat_kanker_apapun,

  -- Laboratorium
  lab.* EXCEPT (hadm_id),
  SAFE_DIVIDE(lab.mean_neutrofil, lab.mean_limfosit) AS rasio_neutrofil_limfosit,

  -- Vital & GCS
  v.* EXCEPT (hadm_id),
  g.* EXCEPT (hadm_id),

  -- Radiologi pra-operasi (NULL = tidak ada laporan kepala pra-operasi)
  rt.exam_name AS rad_jenis_exam,
  rt.prioritas AS rad_prioritas,
  rf.* EXCEPT (hadm_id),
  ru.rad_ukuran_maks_cm,

  -- Teks laporan radiologi pra-operasi (laporan yang sama dengan sumber rad_*)
  rt.note_id   AS rad_note_id,
  rt.charttime AS rad_charttime,
  REGEXP_REPLACE(rt.findings,
    r'(?i)\b(?:metasta\w*|mets?|\w*blastoma\w*|gbm|\w*glioma\w*|astrocytoma\w*|ependymoma\w*|meningioma\w*|schwannoma\w*|neuroma\w*|\w*adenoma\w*|craniopharyngioma\w*|neurocytoma\w*|lymphoma\w*|carcinoma\w*|melanoma\w*|sarcoma\w*|malignan\w*|benign|primary|cancer\w*|neoplas\w*)\b',
    '[MASK]') AS teks_findings_masked,
  rt.findings        AS teks_findings,
  rt.laporan_lengkap AS teks_laporan_lengkap,

  -- Validasi label (BUKAN fitur): pasien menjalani biopsi/operasi -> jaringan diperiksa PA
  IF(o.tgl_operasi IS NOT NULL, 1, 0) AS val_konfirmasi_jaringan,

  -- Label
  k.label,
  CASE k.label WHEN 'jinak' THEN 0 WHEN 'primer_ganas' THEN 1 ELSE 2 END AS label_id
FROM kohort k
LEFT JOIN demografi       dm  USING (hadm_id)
LEFT JOIN icu48           icu USING (hadm_id)
LEFT JOIN dx_flag         f   USING (hadm_id)
LEFT JOIN riwayat_prev    rp  USING (hadm_id)
LEFT JOIN lab                 USING (hadm_id)
LEFT JOIN vital           v   USING (hadm_id)
LEFT JOIN gcs             g   USING (hadm_id)
LEFT JOIN operasi_pertama o   USING (hadm_id)
LEFT JOIN rad_terpilih    rt  USING (hadm_id)
LEFT JOIN rad_fitur       rf  USING (hadm_id)
LEFT JOIN rad_ukuran      ru  USING (hadm_id)
-- Hanya pasien yang punya laporan CT/MRI kepala pra-operasi
WHERE rt.findings IS NOT NULL
ORDER BY k.subject_id;
