import Fluent
import FluentSQL
import Foundation

extension User: Migratable {
    static var migrations: [any Migration] {
        CreateMigration()
        AddSocialPaymentFields()
        AddAccessRole()
        AddVerifiedArtist()
    }

    struct AddVerifiedArtist: AsyncMigration {
        func prepare(on database: any Database) async throws {
            try await database.schema(User.schema)
                .field("is_verified_artist", .bool, .required, .sql(.default(false)))
                .update()
        }

        func revert(on database: any Database) async throws {
            try await database.schema(User.schema)
                .deleteField("is_verified_artist")
                .update()
        }
    }
    
    struct AddAccessRole: AsyncMigration {
        func prepare(on database: any Database) async throws {
            try await database.schema(User.schema)
                .field("access_role", .string)
                .unique(on: "clerk_id")
                .update()
        }
        func revert(on database: any Database) async throws {
            try await database.schema(User.schema)
                .deleteUnique(on: "clerk_id")
                .deleteField("access_role")
                .update()
        }
    }

    struct CreateMigration: AsyncMigration {
        func prepare(on database: any Database) async throws {
            try await database.schema(User.schema)
                .id()
                .field("clerk_id", .string)
                .field("name", .string, .required)
                .field("image_url", .string, .required)
                .field("color", .string, .required)
                .field("order", .int)
                .field("primary_role", .string)
                .field("roles", .array(of: .string), .required)
                .field("long_description", .string)
                .field("short_description", .string)
                .field("is_team_member", .bool, .required)
                .field("authorized_publishers", .array(of: .uuid), .required)
            
            // Socials Group
                .field("socials_facebook", .string)
                .field("socials_twitter", .string)
                .field("socials_linkedin", .string)
                .field("socials_instagram", .string)
                .field("socials_bluesky", .string)
                .field("socials_github", .string)
                .field("socials_mastodon", .string)
                .field("socials_website", .string)
                .field("socials_youtube", .string)
                .create()
        }

        func revert(on database: any Database) async throws {
            try await database.schema(User.schema).delete()
        }
    }

    struct AddSocialPaymentFields: AsyncMigration {
        func prepare(on database: any Database) async throws {
            try await database.schema(User.schema)
                .field("socials_kofi", .string)
                .field("socials_patreon", .string)
                .field("socials_buymeacoffee", .string)
                .field("socials_paypal", .string)
                .field("socials_venmo", .string)
                .field("socials_cashapp", .string)
                .update()
        }

        func revert(on database: any Database) async throws {
            try await database.schema(User.schema)
                .deleteField("socials_cashapp")
                .deleteField("socials_venmo")
                .deleteField("socials_paypal")
                .deleteField("socials_buymeacoffee")
                .deleteField("socials_patreon")
                .deleteField("socials_kofi")
                .update()
        }
    }
}
