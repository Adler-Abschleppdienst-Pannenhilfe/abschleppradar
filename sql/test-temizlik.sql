-- =====================================================================
-- AbschleppRadar — test verilerini temizleme (29.11.2026)
--
-- BU DOSYAYI BAŞTAN SONA ÇALIŞTIRMA.
-- Önce BÖLÜM 1'i çalıştır, sonuçları Claude'a gönder.
-- Silme komutları BÖLÜM 2'de ve onay verince çalıştıracaksın.
-- =====================================================================


-- =====================================================================
-- BÖLÜM 1 — ÖNCE BAK (hiçbir şey silmez, sadece gösterir)
-- Dört sorguyu da çalıştır, sonuçların ekran görüntüsünü gönder.
-- =====================================================================

-- 1.1 — Kayıtlı firmalar. Hangisi gerçek, hangisi test?
select d.id,
       d.firma,
       d.typ,
       d.tel,
       d.approved,
       d.created_at
from public.drivers d
order by d.created_at;

-- 1.2 — Bütün talepler. Hepsi test mi, arada gerçek var mı?
select nr,
       created_at,
       status,
       ort,
       strasse,
       notiz,
       accepted_by is not null as kabul_edildi
from public.requests
order by created_at;

-- 1.3 — Verilen teklifler
select a.id,
       a.request_id,
       d.firma,
       a.created_at
from public.angebote a
left join public.drivers d on d.id = a.driver_id
order by a.created_at;

-- 1.4 — Davet kodları
select code,
       firma,
       email,
       created_at,
       eingeloest_at,
       eingeloest_von is not null as kullanildi
from public.einladungen
order by created_at;


-- =====================================================================
-- BÖLÜM 2 — SİLME
-- BURAYI ŞİMDİ ÇALIŞTIRMA. Bölüm 1'in sonucunu birlikte
-- gördükten sonra, Claude "çalıştır" dediğinde çalıştır.
-- =====================================================================

-- 2.1 — Talepleri ve onlara bağlı her şeyi sil.
--       angebote ve request_contacts zincirleme olarak kendiliğinden gider;
--       bewertungen ve auftrag_log geride NULL satır bırakacağı için
--       onları önce elle siliyoruz.
--
-- begin;
--
--   delete from public.bewertungen
--   where request_id in (select id from public.requests);
--
--   delete from public.auftrag_log
--   where request_id in (select id from public.requests);
--
--   delete from public.requests;
--
-- commit;


-- 2.2 — Kullanılmamış / test davet kodlarını sil.
--       (Kodu Bölüm 1.4'ten alıp buraya yazacağız.)
--
-- delete from public.einladungen where code = 'BURAYA_KOD';


-- 2.3 — Test firmasını silme: SQL ile DEĞİL.
--       Supabase panelinden yapılacak:
--         Authentication → Users → test hesabını bul → Delete user
--       auth kullanıcısı silinince drivers kaydı, teklifleri,
--       değerlendirmeleri ve push cihazları zincirleme siliniyor.
--       QR kodları silinmez, sadece firma bağlantısı boşalır — bu doğru,
--       kodlar havuzda kalsın istiyoruz.


-- =====================================================================
-- SİLİNMEYECEKLER (bilerek)
--   app_settings  — sistem ayarları
--   qr_codes      — QR havuzu
--   partners      — dizin partnerleri
--   admins        — yönetici yetkisi
--   drivers       — sadece test firması, Adler kaydı KALIYOR
-- =====================================================================
