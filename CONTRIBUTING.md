# Contributing to the Radiance backend

Thanks for helping. This guide covers bug reports, ideas, and pull requests for the API behind Radiance.

## Report a bug or suggest a change

Search the existing issues first, then open a new one. For a bug, include the steps to reproduce it, what happened, and what you expected. Report security problems privately by following [SECURITY.md](SECURITY.md).

Open an issue before you start on a large change, such as a new route, a migration, or a change to permissions. We can then agree on the approach before you spend time on it.

## Set up the project

The [README](README.md#run-locally) explains how to run the server and its database locally. The API starts with an empty catalog. Public routes and the tests need no credentials.

To call signed-in routes on your local server, create your own [Clerk](https://clerk.com) application and set `CLERK_ISSUER`, `CLERK_SECRET_KEY`, and `CLERK_ADMIN_IDS` for it. The defaults point to the Radiance accounts, which you can't use locally.

## Send a pull request

1. Fork the repository and create a branch for your change.
2. Add or update tests for behavior changes and run the relevant suites against a disposable PostgreSQL database using the [test setup](docs/testing.md).
3. Update the matching page in [docs](docs) when a route, setting, or permission changes.
4. Open a pull request that explains what changed and how you verified it. Keep it to one topic.

A maintainer has to approve the automated checks on pull requests from outside contributors, so they may not start right away.

Please use your own words in issues, pull requests, and replies.

## License

By contributing, you agree that your contribution is covered by the license of the files you change. That is the [MIT License](LICENSE) for the code, and [Public/LICENSE](Public/LICENSE) for files in `Public`.
