using Microsoft.EntityFrameworkCore.Migrations;

#nullable disable

namespace Bindery.Host.Data.Migrations
{
    /// <inheritdoc />
    public partial class TrackCirculationSyncHealth : Migration
    {
        /// <inheritdoc />
        protected override void Up(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.AddColumn<int>(
                name: "ConsecutiveFailures",
                table: "CirculationAccounts",
                type: "INTEGER",
                nullable: false,
                defaultValue: 0);

            migrationBuilder.AddColumn<int>(
                name: "CredentialRefusals",
                table: "CirculationAccounts",
                type: "INTEGER",
                nullable: false,
                defaultValue: 0);

            migrationBuilder.AddColumn<long>(
                name: "FailingSince",
                table: "CirculationAccounts",
                type: "INTEGER",
                nullable: true);

            migrationBuilder.AddColumn<long>(
                name: "NextAttemptAt",
                table: "CirculationAccounts",
                type: "INTEGER",
                nullable: true);

            migrationBuilder.AddColumn<long>(
                name: "StallNotifiedAt",
                table: "CirculationAccounts",
                type: "INTEGER",
                nullable: true);
        }

        /// <inheritdoc />
        protected override void Down(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.DropColumn(
                name: "ConsecutiveFailures",
                table: "CirculationAccounts");

            migrationBuilder.DropColumn(
                name: "CredentialRefusals",
                table: "CirculationAccounts");

            migrationBuilder.DropColumn(
                name: "FailingSince",
                table: "CirculationAccounts");

            migrationBuilder.DropColumn(
                name: "NextAttemptAt",
                table: "CirculationAccounts");

            migrationBuilder.DropColumn(
                name: "StallNotifiedAt",
                table: "CirculationAccounts");
        }
    }
}
