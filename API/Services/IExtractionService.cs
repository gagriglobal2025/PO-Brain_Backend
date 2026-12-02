using POBrain.API.Models.Common;
using POBrain.API.Models.Extractions;

namespace POBrain.API.Services;

public interface IExtractionService
{
    Task<PagedResponse<ExtractionDto>> GetAllAsync(string? search, int page, int pageSize, string? erpStatus = null, string? errorCode = null);
    Task<PagedResponse<ExtractionDto>> GetAllWithFiltersAsync(ExtractionFilterRequest filter);
    Task<ExtractionDto?> GetByPoNumberAsync(string poNumber);
    Task<bool> MarkAsSeenAsync(string poNumber);
    Task<byte[]> ExportToCsvAsync(ExtractionFilterRequest filter);
}
