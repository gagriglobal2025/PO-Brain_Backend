# PO-Brain: Python Pipeline & Rerun Technical Architecture

## 1. System Mission & Architectural Scope
**PO-Brain** is an automated, AI-driven purchase order ingestion and ERP integration system developed for Hyma Synthesis. The pipeline is architected around two core engines:
1. **The Automated Python Pipeline (`unified_po_extractor.py`)**: A daemon service that continuously polls branch email inboxes, extracts structured order data from emails and PDF attachments using computer vision and LLMs, enriches chemical names from the ERP master catalog, validates pricing, inserts transactions into ERP tables, and triggers order acknowledgment emails.
2. **The Centralized API Rerun Engine (`FailedTransactionService.cs`)**: A high-reliability REST API service that allows operations teams to reprocess failed transactions via the web portal after correcting underlying data issues (e.g., registering new customer accounts), atomically writing to the ERP and sending acknowledgment emails.

---

## 2. End-to-End System Architecture Diagram

```mermaid
sequenceDiagram
    autonumber
    actor Customer as Customer / Vendor
    participant IMAP as Mail Server (IMAP)
    participant PyEngine as Python Extractor (unified_po_extractor.py)
    participant OpenAI as OpenAI GPT-4o
    participant ERP_DB as MS SQL Server (PO-Brain & ERP DB)
    participant CoreAPI as Backend API (ASP.NET Core 8)
    participant WebUI as Web Portal (React + Vite)

    %% Automatic Ingestion Flow
    Customer->>IMAP: Send PO Email with PDF Attachment
    PyEngine->>IMAP: Poll Unread Emails (Bangalore / Hyderabad)
    IMAP-->>PyEngine: Fetch RFC822 Raw Email + Attachments
    PyEngine->>PyEngine: Extract Text (pdfplumber) or OCR Fallback (Tesseract)
    PyEngine->>OpenAI: Structured Prompting (PO Header, Line Items, Amounts)
    OpenAI-->>PyEngine: Raw JSON Line Items
    PyEngine->>PyEngine: Fallback Vendor Email to 'From:' header if missing in PDF
    PyEngine->>ERP_DB: Auto-Enrich Chemical Names (tblGroupSubNames)
    PyEngine->>ERP_DB: Validate Customer (tblRegistration) & Commercial Prices
    
    alt Validation Passed (Complete Commercial PO)
        PyEngine->>ERP_DB: Atomic Insert: pobrain_* + tblClientOrder + tblComment
        PyEngine->>CoreAPI: POST /api/emails/order-acknowledgment
        CoreAPI-->>Customer: Order Acknowledgment Email (with Disclaimer Banner)
        PyEngine->>IMAP: Move Email to 'processed' folder
    else Validation Failed (e.g. Missing Prices or Unregistered Customer)
        PyEngine->>ERP_DB: Insert into pobrain_failed_transactions
        PyEngine->>IMAP: Move Email to 'failed' folder
    end

    %% Manual Rerun Flow via Web Portal
    WebUI->>CoreAPI: GET /api/failed-transactions
    CoreAPI-->>WebUI: List of Failed POs (Rerun disabled for Missing Prices)
    actor Admin as Operations / Admin
    Admin->>WebUI: Click "Rerun" (after adding customer / correcting data)
    WebUI->>CoreAPI: POST /api/failed-transactions/{id}/rerun
    CoreAPI->>ERP_DB: Atomic Insert into tblClientOrder + tblComment + SAT_WebOrder_Tracking
    CoreAPI->>ERP_DB: Mark pobrain_failed_transactions.is_reprocessed = 1
    CoreAPI->>CoreAPI: Trigger EmailService.SendOrderAcknowledgmentAsync
    CoreAPI-->>Customer: Order Acknowledgment Email (Route to configured override)
    CoreAPI-->>WebUI: 200 OK (New Order ID Generated)
```

---

## 3. Python Ingestion & Processing Pipeline (`unified_po_extractor.py`)

The production Python script [unified_po_extractor.py](file:///e:/narayana/PO-Brain/Backend_API&DB/Extraction_file_python/unified_po_extractor.py) operates as a fault-tolerant daemon. Below is the detailed breakdown of each processing phase.

### Phase 1: Branch Ingestion & IMAP Lifecycle Management
- **Multi-Branch Polling**: Supports dedicated branch mailboxes (Bangalore: `narayanagagri@gmail.com`, Hyderabad).
- **UID Tracking**: Connects securely via IMAP SSL/TLS (`imap.gmail.com:993`), querying for `UNSEEN` messages.
- **Message Parsing**: Extracts subject, date, RFC822 body parts, Message-ID, and downloads attachments.
- **Correlation ID**: Generates a system-wide tracking identifier (`EMAIL-YYYYMMDD-HHMMSS-<UID>`) assigned to every log entry, workflow step, and table row.
- **Folder Transitions**:
  - `processed/`: Ingested successfully into ERP.
  - `failed/`: Encountered critical validation or parsing error.
  - `skipped/`: Non-PO emails (marketing, newsletters, spam).

### Phase 2: Document Preprocessing & OCR
- **MIME Multipart Deconstruction**: Isolates PDF attachments and inline email tables.
- **Direct PDF Vector Extraction**: Uses `pdfplumber` and `PyMuPDF (fitz)` to extract digital text, retaining bounding box coordinates and table structure.
- **OCR Vision Fallback**: If the extracted character count is `< 50` (scanned document, flat image, or low-quality fax), it dynamically rasterizes pages to 300 DPI images (`pdf2image`) and runs `pytesseract` OCR to recover raw textual content.
- **Email Body Fallback**: When no attachment is present, parses raw HTML/plain-text bodies with `BeautifulSoup` (using `lxml`).

### Phase 3: AI Semantic Extraction (OpenAI GPT-4o)
- **Prompt Engineering**: Submits cleaned text to OpenAI GPT-4o with strict extraction schemas.
- **17 Normalized Fields**:
  - `po_number`, `po_date`, `vendor_name`, `vendor_email`, `delivery_address`
  - `cat_number`, `cas_number`, `product_name`, `quantity`, `unit_of_measure`, `pack_size`
  - `unit_price`, `amount`, `discount`, `discount_price`, `hsn_code`, `gst_rate`
- **JSON Sanitization (`clean_and_parse_json`)**: Strips markdown backticks (````json ... ````), isolates JSON array boundaries (`[...]`), and loads the payload into native Python dictionaries.

### Phase 4: Sender Email Fallback & Master Data Auto-Enrichment
To prevent data contamination and ensure ERP compatibility, the Python pipeline applies two deterministic enrichment rules:

1. **Sender Email Fallback Rule**:
   - If a customer PO PDF does not contain an explicit vendor email, PO-Brain **strictly falls back to the sender's email address (`From:`)** taken from the email headers.
   - Internal receiving branch inboxes (e.g. `narayanagagri@gmail.com`) are never assigned as the customer email.
2. **Master Chemical Catalog Enrichment (`resolve_product_details`)**:
   - When extracted line items contain generic names (e.g. "Unspecified Item"), missing names, or just catalog numbers (e.g. `ASM1859`), PO-Brain queries `dbo.tblGroupSubNames`:
     ```sql
     SELECT TOP 1 ChemicalName, CASNo, CatNo, HSNCode, GSTTAX 
     FROM dbo.tblGroupSubNames 
     WHERE CatNo = ? OR CASNo = ?
     ```
   - Automatically enriches both the PO-Brain tables and the ERP order with the official master chemical name (e.g., `Methyl formate, 95%`).

### Phase 5: Pricing Validation Gate & Quotation Handling
- **Missing Price Detection**: Analyzes line item unit prices and amounts.
- **Quotation Required Gate**: If commercial pricing is missing or zero (e.g., in RFQs or customer inquiries without pre-agreed pricing), PO-Brain:
  1. Prevents premature insertion of ₹0 records into `dbo.tblClientOrder`.
  2. Flags the transaction as `MISSING_PRICE` / `Quotation Required`.
  3. Records the order in `dbo.pobrain_failed_transactions` for commercial quotation.

### Phase 6: Database Persistence & Atomic ERP Integration
- **Transaction Block 1 (PO-Brain Domain)**:
  - Writes to `dbo.pobrain_purchase_orders` (`po_number`, `po_date`, `created_at`, `vendor_name`, `total_amount`).
  - Writes line items to `dbo.pobrain_purchase_order_line_items`.
  - Logs execution timings in `dbo.pobrain_workflow_steps`.
- **Transaction Block 2 (Legacy ERP Domain)**:
  - Generates next sequential `OrderID` from `dbo.tblClientOrder`.
  - Inserts line items into `dbo.tblClientOrder` (linking `PersonID` from `dbo.tblRegistration`).
  - Inserts delivery notes and remarks into `dbo.tblComment`.
  - Tracks web order state in `dbo.SAT_WebOrder_Tracking`.
  - Sets `is_erp_inserted = 1`, `erp_order_id = <OrderID>`, and `status_id = 2` (Success).

### Phase 7: Order Acknowledgment Email Dispatch
- **Centralized API Integration**: Calls the backend API endpoint (`POST /api/emails/order-acknowledgment`).
- **Direct SMTP Fallback**: If the API is unreachable, directly connects to SMTP (`smtp.gmail.com:587`) using TLS.
- **Recipient Override Routing**: Reads `OrderAcknowledgmentRecipientEmail` from `appsettings.json`. When set, order acknowledgments are routed **strictly and exclusively** to that address, and all secondary CCs are suppressed.
- **Automated Notice Banner**: Prepends a clear, professional notification banner at the top of the email:
  > **ℹ Automated Order Acknowledgment Notice**: This email was automatically generated and processed by the **PO-Brain Automation System** following successful ERP order creation.

---

## 4. The Rerun Process via Centralized API (`FailedTransactionService.cs`)

When an automated ingestion fails (e.g., a customer is not yet registered in `dbo.tblRegistration` or required manual validation), the order is captured in `dbo.pobrain_failed_transactions`. Rather than re-parsing the email or PDF from scratch, the system exposes an atomic **Rerun Engine** via the ASP.NET Core API.

```mermaid
flowchart TD
    A["User triggers Rerun from Portal<br/>POST /api/failed-transactions/{id}/rerun"] --> B["FailedTransactionService.RerunAsync"]
    B --> C["Fetch Failed Record from pobrain_failed_transactions"]
    C --> D{"Customer Registered?<br/>(Check dbo.tblRegistration)"}
    D -- "No" --> E["Return Error: Customer account still not registered"]
    D -- "Yes" --> F{"Pricing Valid?<br/>(Unit Price > 0)"}
    F -- "Missing Price" --> G["Blocked: Quotation Required (Rerun disabled in UI)"]
    F -- "Valid Price" --> H["Begin Atomic SQL Transaction"]
    
    H --> I["Generate next OrderID in dbo.tblClientOrder"]
    I --> J["INSERT into dbo.tblClientOrder"]
    J --> K["INSERT into dbo.tblComment (PO remarks)"]
    K --> L["INSERT into dbo.SAT_WebOrder_Tracking"]
    L --> M["UPDATE pobrain_failed_transactions<br/>SET is_reprocessed = 1, reprocessed_at = NOW()"]
    M --> N["UPDATE pobrain_emails<br/>SET erp_insertion_status = 'SUCCESS'"]
    N --> O["COMMIT TRANSACTION"]
    
    O --> P["Invoke IEmailService.SendOrderAcknowledgmentAsync"]
    P --> Q{"Override Recipient Configured in appsettings.json?"}
    Q -- "Yes" --> R["Route ONLY to override email (Suppress CCs)"]
    Q -- "No" --> S["Send to customer email + internal CCs"]
    R --> T["Return Success Response to UI<br/>(Order #Created)"]
    S --> T
```

### 4.1 Detailed Rerun Execution Steps

1. **Endpoint Trigger**:
   - `POST /api/failed-transactions/{id}/rerun` (authorized via JWT Bearer token).
   - Processed by [FailedTransactionService.cs](file:///e:/narayana/PO-Brain/Backend_API&DB/API/Services/FailedTransactionService.cs).
2. **Resolution & Validation**:
   - Retrieves the failed transaction row (`failed_id`, `po_number`, `product_name`, `quantity`, `amount`, `email_from`).
   - Resolves customer details from `dbo.tblRegistration` matching `email_from`. If not registered, returns a structured error: *"Customer is not registered in ERP. Please create customer account in tblRegistration first."*
   - Resolves catalog number and master chemical name from `dbo.tblGroupSubNames`.
3. **Atomic ERP Insertion (Transaction Scope)**:
   - Queries `SELECT ISNULL(MAX(OrderID), 0) + 1 FROM dbo.tblClientOrder`.
   - Inserts the complete order row into `dbo.tblClientOrder` with resolved HSN, GST, CAS, pack size, quantity, unit price, and discount.
   - Inserts PO number into `dbo.tblComment`.
   - Inserts web tracking row into `dbo.SAT_WebOrder_Tracking`.
   - Updates `dbo.pobrain_failed_transactions`:
     ```sql
     UPDATE dbo.pobrain_failed_transactions
     SET is_reprocessed = 1,
         reprocessed_by = @User,
         reprocessed_at = DATEADD(MINUTE, 330, GETUTCDATE()),
         updated_at = DATEADD(MINUTE, 330, GETUTCDATE())
     WHERE failed_id = @FailedId
     ```
   - Updates `dbo.pobrain_emails` setting `erp_insertion_status = 'SUCCESS'` and `status_id = 2`.
   - Commits the SQL transaction.
4. **Order Acknowledgment Dispatch on Rerun**:
   - Instantiates an `OrderAcknowledgmentEmailRequest` with `OrderId = newOrderId`, `PoNumber = poNumber`, and `RecipientEmail = failedRecord.EmailFrom`.
   - Calls `await emailService.SendOrderAcknowledgmentAsync(emailReq)`.
   - Automatically loads line items from `dbo.tblClientOrder` and customer details from `dbo.tblRegistration`.
   - Respects `OrderAcknowledgmentRecipientEmail` in `appsettings.json` so test reruns go strictly to the designated address without notifying live customers.
   - Embeds the official automated notice banner.
5. **UI Protection**:
   - In [FailedTransactions.tsx](file:///e:/narayana/PO-Brain/PO-Brain_WEB/src/pages/FailedTransactions.tsx), the Rerun button is **automatically hidden** for orders with missing prices, rendering `<Badge>Quotation Required</Badge>` instead.

---

## 5. Database Schema & State Mapping

| Logical Stage | Primary Table | Operation | Core Attributes |
| :--- | :--- | :--- | :--- |
| **Email Ingest** | `dbo.pobrain_emails` | `INSERT` / `UPDATE` | `mail_uid`, `email_from`, `email_subject`, `status_id`, `erp_insertion_status` |
| **Attachments** | `dbo.pobrain_email_attachments` | `INSERT` | `email_id`, `file_name`, `file_path`, `file_size_bytes`, `status_id` |
| **AI Extraction** | `dbo.pobrain_extraction_jobs` | `INSERT` / `UPDATE` | `raw_extraction_json`, `items_extracted`, `duration_ms` |
| **PO Master** | `dbo.pobrain_purchase_orders` | `INSERT` / `UPDATE` | `po_number`, `po_date`, `created_at`, `vendor_name`, `vendor_email`, `total_amount`, `is_erp_inserted`, `erp_order_id` |
| **Line Items** | `dbo.pobrain_purchase_order_line_items` | `INSERT` | `po_id`, `product_name`, `cat_number`, `cas_number`, `quantity`, `unit_price`, `amount` |
| **ERP Master Order** | `dbo.tblClientOrder` | `INSERT` | `OrderID`, `PersonID`, `ItemCode`, `CASNo`, `ChemicalName`, `Quantity`, `UnitPrice`, `Price`, `DiscountPrice`, `GstPrice` |
| **ERP Comments** | `dbo.tblComment` | `INSERT` | `OrderID`, `Comment` (`"Purchase Order: <PO#>"`) |
| **ERP Tracking** | `dbo.SAT_WebOrder_Tracking` | `INSERT` | `Order_No`, `Order_Date`, `IP_Address`, `Status` (`"Confirmed"`) |
| **Failure Log** | `dbo.pobrain_failed_transactions` | `INSERT` / `UPDATE` | `po_number`, `email_from`, `amount`, `error_reason`, `is_reprocessed`, `reprocessed_at` |
| **Audit & Profiling** | `dbo.pobrain_workflow_steps` | `INSERT` | `email_id`, `stage_id`, `status_id`, `duration_ms`, `remarks` |

---

## 6. Failure Modes & Operational Recovery Matrix

| Failure Mode | Trigger Condition | System Behavior | Recovery Action |
| :--- | :--- | :--- | :--- |
| **`MISSING_PRICE`** | PO PDF or email contains line items without commercial pricing. | Skipped from ERP insertion. Logged in `pobrain_failed_transactions`. Displayed with `Missing Price` amber badge. Rerun button hidden. | Sales team issues formal quotation to customer. After pricing agreement, manual PO is placed or re-sent. |
| **`CUSTOMER_UNREGISTERED`** | Customer email / company not matched in `dbo.tblRegistration`. | ERP insert skipped. Logged in `pobrain_failed_transactions` with `[CUSTOMER_UNREGISTERED]`. | Create customer master record in `dbo.tblRegistration`. Click **Rerun** in Web Portal. |
| **`MISSING_PRODUCT_NAME`** | PDF only lists catalog code (e.g. `ASM1859`) or "Unspecified". | System queries `dbo.tblGroupSubNames` and auto-enriches chemical name. | Automatic self-healing (no manual intervention required). |
| **`DUPLICATE_ORDER`** | PO number already exists in `pobrain_purchase_orders` or `tblClientOrder`. | Pipeline skips duplicate insertion. Email moved to `skipped/`. Notification sent. | Prevents double-billing and duplicate fulfillment. |
| **`UNREADABLE_SCAN`** | Image-only PDF with resolution `< 150 DPI` or broken font matrices. | `pdfplumber` character count `< 50`. System triggers Tesseract OCR fallback at 300 DPI. | Self-healing OCR. If OCR fails, flagged for human review. |

---

## 7. Configuration & Environment Reference

### Python Pipeline (`unified_po_extractor.py`)
```python
ENABLE_OUTBOUND_EMAILS  = True      # Enables order acknowledgment dispatch
IMAP_POLL_INTERVAL      = 60        # Seconds between mailbox checks
IMAP_PROCESSED_FOLDER   = "processed"
IMAP_FAILED_FOLDER      = "failed"
IMAP_SKIPPED_FOLDER     = "skipped"
```

### Backend API Configuration (`appsettings.json`)
```json
{
  "ConnectionStrings": {
    "DefaultConnection": "Server=3.109.43.10,8016;Database=hyma_testdb;User Id=avrasynt_db;Password=...;"
  },
  "CorsSettings": {
    "AllowedOrigins": [
      "https://pobrainhyma.com",
      "https://coreapiv1pobrain.pobrainhyma.com",
      "http://localhost:8080"
    ]
  },
  "SmtpSettings": {
    "Server": "smtp.gmail.com",
    "Port": 587,
    "Username": "ggitggitggit@gmail.com",
    "FromEmail": "info@hymasynthesis.com",
    "FromName": "Hyma Synthesis Pvt. Ltd",
    "OrderAcknowledgmentRecipientEmail": "plnarayana23@gmail.com",
    "InternalCcEmails": [ "plnarayana23@gmail.com" ],
    "EnableSsl": true
  }
}
```

---

## 8. CLI Commands & Service Operations

```bash
# 1. Test database connectivity
python unified_po_extractor.py --test-db

# 2. Run Python ingestion daemon in continuous polling mode
python unified_po_extractor.py

# 3. Process a single local .eml file offline for diagnostics
python unified_po_extractor.py --file path/to/sample_order.eml

# 4. Build and run backend API locally
cd "e:\narayana\PO-Brain\Backend_API&DB\API"
dotnet run

# 5. Build production frontend
cd "e:\narayana\PO-Brain\PO-Brain_WEB"
npm run build
```
