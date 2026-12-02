-- ============================================================================
-- PO-Brain 60-Day Rolling Retention Cleanup
-- Deletes only dbo.pobrain_* operational/log data older than @RetentionDays.
-- Never touches ERP tables (Orders, OrderDtls, tblRegistration, etc.)
-- or lookup/user tables (pobrain_users, pobrain_lkp_*, pobrain_erp_errors_master).
-- ============================================================================
CREATE OR ALTER PROCEDURE dbo.sp_pobrain_retention_cleanup
    @RetentionDays INT = 60,
    @DryRun        BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @RetentionDays < 1
    BEGIN
        RAISERROR('RetentionDays must be >= 1.', 16, 1);
        RETURN;
    END

    -- All PO-Brain timestamps are stored in IST (UTC+05:30)
    DECLARE @NowIst     DATETIME2 = DATEADD(MINUTE, 330, GETUTCDATE());
    DECLARE @CutoffDate DATETIME2 = DATEADD(DAY, -@RetentionDays, @NowIst);

    DECLARE @OldEmailIds TABLE (email_id BIGINT PRIMARY KEY);
    INSERT INTO @OldEmailIds (email_id)
    SELECT email_id
    FROM dbo.pobrain_emails
    WHERE created_at < @CutoffDate;

    DECLARE @OldPoIds TABLE (po_id BIGINT PRIMARY KEY);
    INSERT INTO @OldPoIds (po_id)
    SELECT po_id
    FROM dbo.pobrain_purchase_orders
    WHERE email_id IN (SELECT email_id FROM @OldEmailIds);

    DECLARE @OldAttIds TABLE (attachment_id BIGINT PRIMARY KEY);
    INSERT INTO @OldAttIds (attachment_id)
    SELECT attachment_id
    FROM dbo.pobrain_email_attachments
    WHERE email_id IN (SELECT email_id FROM @OldEmailIds);

    IF @DryRun = 1
    BEGIN
        SELECT
            @CutoffDate AS CutoffDateIst,
            (SELECT COUNT(*) FROM dbo.pobrain_purchase_order_line_items WHERE po_id IN (SELECT po_id FROM @OldPoIds)) AS LineItemsToDelete,
            (SELECT COUNT(*) FROM dbo.pobrain_purchase_orders WHERE po_id IN (SELECT po_id FROM @OldPoIds)) AS PurchaseOrdersToDelete,
            (SELECT COUNT(*) FROM dbo.pobrain_failed_transactions WHERE email_id IN (SELECT email_id FROM @OldEmailIds)) AS FailedTransactionsToDelete,
            (SELECT COUNT(*) FROM dbo.pobrain_error_logs WHERE email_id IN (SELECT email_id FROM @OldEmailIds) OR occurred_at < @CutoffDate) AS ErrorLogsToDelete,
            (SELECT COUNT(*) FROM dbo.pobrain_processing_logs WHERE email_id IN (SELECT email_id FROM @OldEmailIds) OR logged_at < @CutoffDate) AS ProcessingLogsToDelete,
            (SELECT COUNT(*) FROM dbo.pobrain_workflow_steps WHERE email_id IN (SELECT email_id FROM @OldEmailIds)) AS WorkflowStepsToDelete,
            (SELECT COUNT(*) FROM @OldAttIds) AS AttachmentsToDelete,
            (SELECT COUNT(*) FROM @OldEmailIds) AS EmailsToDelete,
            (SELECT COUNT(*) FROM dbo.pobrain_system_health_snapshots WHERE snapshot_at < @CutoffDate) AS HealthSnapshotsToDelete,
            (SELECT COUNT(*) FROM dbo.pobrain_audit_logs WHERE changed_at < @CutoffDate) AS AuditLogsToDelete;
        RETURN;
    END

    DECLARE @DeletedLineItems       INT = 0,
            @DeletedPurchaseOrders  INT = 0,
            @DeletedFailedTx        INT = 0,
            @DeletedErrorLogs       INT = 0,
            @DeletedProcessingLogs  INT = 0,
            @DeletedWorkflowSteps   INT = 0,
            @DeletedJobs            INT = 0,
            @DeletedAttachments     INT = 0,
            @DeletedEmails          INT = 0,
            @DeletedHealthSnapshots INT = 0,
            @DeletedAuditLogs       INT = 0,
            @DeletedNotifications   INT = 0,
            @DeletedPasswordResets  INT = 0,
            @DeletedRefreshTokens   INT = 0;

    BEGIN TRANSACTION;

        -- 1. Email-linked children (FK-safe child-to-parent order)
        DELETE FROM dbo.pobrain_purchase_order_line_items
        WHERE po_id IN (SELECT po_id FROM @OldPoIds);
        SET @DeletedLineItems = @@ROWCOUNT;

        DELETE FROM dbo.pobrain_purchase_orders
        WHERE po_id IN (SELECT po_id FROM @OldPoIds);
        SET @DeletedPurchaseOrders = @@ROWCOUNT;

        DELETE FROM dbo.pobrain_failed_transactions
        WHERE email_id IN (SELECT email_id FROM @OldEmailIds);
        SET @DeletedFailedTx = @@ROWCOUNT;

        DELETE FROM dbo.pobrain_error_logs
        WHERE email_id IN (SELECT email_id FROM @OldEmailIds)
           OR occurred_at < @CutoffDate;
        SET @DeletedErrorLogs = @@ROWCOUNT;

        DELETE FROM dbo.pobrain_processing_logs
        WHERE email_id IN (SELECT email_id FROM @OldEmailIds)
           OR logged_at < @CutoffDate;
        SET @DeletedProcessingLogs = @@ROWCOUNT;

        DELETE FROM dbo.pobrain_workflow_steps
        WHERE email_id IN (SELECT email_id FROM @OldEmailIds);
        SET @DeletedWorkflowSteps = @@ROWCOUNT;

        -- Delete extraction jobs tied to old attachments or old body-only emails,
        -- while guarding against any job still referenced by kept POs/errors/failed rows.
        DELETE j
        FROM dbo.pobrain_extraction_jobs j
        WHERE (
                j.attachment_id IN (SELECT attachment_id FROM @OldAttIds)
             OR (j.attachment_id IS NULL AND j.created_at < @CutoffDate)
              )
          AND NOT EXISTS (SELECT 1 FROM dbo.pobrain_purchase_orders po WHERE po.extraction_job_id = j.job_id)
          AND NOT EXISTS (SELECT 1 FROM dbo.pobrain_failed_transactions ft WHERE ft.extraction_job_id = j.job_id)
          AND NOT EXISTS (SELECT 1 FROM dbo.pobrain_error_logs el WHERE el.job_id = j.job_id);
        SET @DeletedJobs = @@ROWCOUNT;

        DELETE FROM dbo.pobrain_email_attachments
        WHERE attachment_id IN (SELECT attachment_id FROM @OldAttIds)
          AND NOT EXISTS (SELECT 1 FROM dbo.pobrain_extraction_jobs j WHERE j.attachment_id = dbo.pobrain_email_attachments.attachment_id)
          AND NOT EXISTS (SELECT 1 FROM dbo.pobrain_error_logs el WHERE el.attachment_id = dbo.pobrain_email_attachments.attachment_id);
        SET @DeletedAttachments = @@ROWCOUNT;

        DELETE FROM dbo.pobrain_emails
        WHERE email_id IN (SELECT email_id FROM @OldEmailIds)
          AND NOT EXISTS (SELECT 1 FROM dbo.pobrain_email_attachments a WHERE a.email_id = dbo.pobrain_emails.email_id)
          AND NOT EXISTS (SELECT 1 FROM dbo.pobrain_purchase_orders po WHERE po.email_id = dbo.pobrain_emails.email_id)
          AND NOT EXISTS (SELECT 1 FROM dbo.pobrain_failed_transactions ft WHERE ft.email_id = dbo.pobrain_emails.email_id)
          AND NOT EXISTS (SELECT 1 FROM dbo.pobrain_error_logs el WHERE el.email_id = dbo.pobrain_emails.email_id);
        SET @DeletedEmails = @@ROWCOUNT;

        -- 2. Standalone operational/log tables
        DELETE FROM dbo.pobrain_system_health_snapshots
        WHERE snapshot_at < @CutoffDate;
        SET @DeletedHealthSnapshots = @@ROWCOUNT;

        DELETE FROM dbo.pobrain_audit_logs
        WHERE changed_at < @CutoffDate;
        SET @DeletedAuditLogs = @@ROWCOUNT;

        DELETE FROM dbo.pobrain_notifications
        WHERE created_at < @CutoffDate;
        SET @DeletedNotifications = @@ROWCOUNT;

        DELETE FROM dbo.pobrain_password_resets
        WHERE created_at < @CutoffDate;
        SET @DeletedPasswordResets = @@ROWCOUNT;

        DELETE FROM dbo.pobrain_refresh_tokens
        WHERE expires_at < @CutoffDate OR created_at < @CutoffDate;
        SET @DeletedRefreshTokens = @@ROWCOUNT;

    COMMIT TRANSACTION;

    SELECT
        @CutoffDate             AS CutoffDateIst,
        @DeletedLineItems       AS DeletedLineItems,
        @DeletedPurchaseOrders  AS DeletedPurchaseOrders,
        @DeletedFailedTx        AS DeletedFailedTransactions,
        @DeletedErrorLogs       AS DeletedErrorLogs,
        @DeletedProcessingLogs  AS DeletedProcessingLogs,
        @DeletedWorkflowSteps   AS DeletedWorkflowSteps,
        @DeletedJobs            AS DeletedExtractionJobs,
        @DeletedAttachments     AS DeletedAttachments,
        @DeletedEmails          AS DeletedEmails,
        @DeletedHealthSnapshots AS DeletedHealthSnapshots,
        @DeletedAuditLogs       AS DeletedAuditLogs,
        @DeletedNotifications   AS DeletedNotifications,
        @DeletedPasswordResets  AS DeletedPasswordResets,
        @DeletedRefreshTokens   AS DeletedRefreshTokens;
END
GO
