using Microsoft.EntityFrameworkCore;
using POBrain.API.Data;

namespace POBrain.API.Services;

/// <summary>
/// Periodically executes dbo.sp_pobrain_retention_cleanup to enforce the configured
/// rolling retention window on pobrain_* tables without touching ERP tables.
/// </summary>
public class RetentionCleanupService(
    IServiceScopeFactory serviceScopeFactory,
    IConfiguration configuration,
    ILogger<RetentionCleanupService> logger) : BackgroundService
{
    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        // Short initial delay so API startup/health checks complete first
        await Task.Delay(TimeSpan.FromSeconds(30), stoppingToken);

        while (!stoppingToken.IsCancellationRequested)
        {
            var retentionDays = Math.Max(1, configuration.GetValue<int?>("ApiSettings:RetentionDays") ?? 60);
            var intervalHours = Math.Max(1, configuration.GetValue<int?>("ApiSettings:RetentionCheckIntervalHours") ?? 24);

            try
            {
                using var scope = serviceScopeFactory.CreateScope();
                var db = scope.ServiceProvider.GetRequiredService<PoBrainDbContext>();

                var results = await db.Database
                    .SqlQuery<CleanupResult>($"EXEC dbo.sp_pobrain_retention_cleanup @RetentionDays = {retentionDays}, @DryRun = 0")
                    .ToListAsync(stoppingToken);

                var res = results.FirstOrDefault();
                if (res is not null)
                {
                    logger.LogInformation(
                        "Retention cleanup completed (RetentionDays={RetentionDays}, Cutoff={Cutoff:yyyy-MM-dd HH:mm:ss}): " +
                        "Emails={Emails}, POs={POs}, LineItems={LineItems}, FailedTx={FailedTx}, " +
                        "ProcessingLogs={Logs}, ErrorLogs={Errors}, WorkflowSteps={Steps}, HealthSnapshots={Snapshots}",
                        retentionDays, res.CutoffDateIst,
                        res.DeletedEmails, res.DeletedPurchaseOrders, res.DeletedLineItems, res.DeletedFailedTransactions,
                        res.DeletedProcessingLogs, res.DeletedErrorLogs, res.DeletedWorkflowSteps, res.DeletedHealthSnapshots);
                }
            }
            catch (OperationCanceledException) when (stoppingToken.IsCancellationRequested)
            {
                break;
            }
            catch (Exception ex)
            {
                logger.LogError(ex, "Error running pobrain retention cleanup (RetentionDays={RetentionDays})", retentionDays);
            }

            await Task.Delay(TimeSpan.FromHours(intervalHours), stoppingToken);
        }
    }

    private sealed class CleanupResult
    {
        public DateTime CutoffDateIst { get; set; }
        public int DeletedLineItems { get; set; }
        public int DeletedPurchaseOrders { get; set; }
        public int DeletedFailedTransactions { get; set; }
        public int DeletedErrorLogs { get; set; }
        public int DeletedProcessingLogs { get; set; }
        public int DeletedWorkflowSteps { get; set; }
        public int DeletedExtractionJobs { get; set; }
        public int DeletedAttachments { get; set; }
        public int DeletedEmails { get; set; }
        public int DeletedHealthSnapshots { get; set; }
        public int DeletedAuditLogs { get; set; }
        public int DeletedNotifications { get; set; }
        public int DeletedPasswordResets { get; set; }
        public int DeletedRefreshTokens { get; set; }
    }
}
