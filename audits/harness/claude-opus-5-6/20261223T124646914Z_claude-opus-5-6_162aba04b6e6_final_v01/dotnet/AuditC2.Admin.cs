using System.Net;
using Biatec.Chat.Api.Tenancy;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;

namespace Biatec.Chat.Tests.Admin;

public sealed partial class AdminDashboardTests
{
    [Fact]
    public async Task AuditC2_the_platform_admin_sign_in_is_not_served_on_a_customer_tenant_host()
    {
        var customer = TenantSeed.BiatecChat();
        customer.Id = "customer";
        customer.Host = "chat.customer.example";
        using var f = Factory().WithWebHostBuilder(b => b.ConfigureTestServices(s =>
        {
            s.RemoveAll<ITenantStore>();
            s.AddSingleton<ITenantStore>(new MemoryTenantStore(TenantSeed.BiatecChat(), customer));
        }));
        using var client = f.CreateClient(new() { AllowAutoRedirect = false, HandleCookies = false });
        var r = new HttpRequestMessage(HttpMethod.Get, "http://chat.customer.example/admin/auth/login");
        r.Headers.TryAddWithoutValidation("Sec-Fetch-Site", "none");
        Assert.Equal(HttpStatusCode.NotFound, (await client.SendAsync(r)).StatusCode);
    }
}
