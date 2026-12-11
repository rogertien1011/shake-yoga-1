# SHAKE YOGA 選課與報到管理系統（更新版）

## 本次更新重點
1. **3 小時內取消與候補扣點規則**：
   - 開課前 **3 小時以上**取消預約：退還 1 點。
   - 開課前 **3 小時內**取消預約：**允許取消，但依然扣點（不退點）**。
   - **候補成員**：加入候補時不扣點；**直到完成報到（掃碼或教練點名）時才扣 1 點**。三小時內或課程結束前未報到完成，皆不扣點。
2. **雙向 QR Code 報到（保留原先手動點名）**：
   - **教練產出課程 QR Code → 學員掃描報到**：教練端點選「顯示課程報到 QR Code」，學員可用手機相機、LINE 或系統內「掃碼報到」完成報到。
   - **學員產出專屬 QR Code → 教練掃描報到**：學員於「我的預約」點選「出示報到 QR Code」，由教練端「掃描學員 QR Code」完成報到。
3. **修復登入時 `profiles` RLS 報錯**：
   - `supabase/schema.sql` 已補齊 `profiles` 的 `INSERT` 與 `UPDATE` RLS 權限原則。

## 部署步驟
1. **更新 Supabase 資料庫**：進入 Supabase **SQL Editor**，依序分段執行 `supabase/schema.sql`（若資料表已存在，只需執行第 3 區的 `profiles` RLS 原則與第 4 區的函式更新即可）。
2. **更新 GitHub / Vercel**：將 `index.html` 上傳覆蓋至 GitHub 儲存庫（並填入第 380–381 行的 `DEFAULT_SUPABASE_URL` 與 `DEFAULT_SUPABASE_ANON_KEY`），Vercel 將自動重新部署生效。
