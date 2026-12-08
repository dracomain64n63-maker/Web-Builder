# Website IPA Builder

Website IPA Builder follows the BuildBox-style flow: configure an app on the iPhone, send the build request to your own GitHub repository, let GitHub's macOS runner compile it, and retrieve the unsigned IPA back into the Builder app.

## What happens when you tap Build IPA

1. The app reads the GitHub username associated with your saved token.
2. It checks the repository name you entered and confirms that the repository belongs to that GitHub account.
3. It automatically installs or updates the reusable `.github/workflows/build.yml`, `WebsiteApp/project.yml`, and `WebsiteApp/Sources/WebsiteApp.swift` files in that repository. You do not have to manually create or edit the build workflow in the destination repository.
4. It sends the app name, HTTPS website URL, and compressed icon as workflow inputs.
5. GitHub Actions runs the reusable macOS/Xcode build and uploads the `Website-IPA` artifact.
6. The Builder monitors the run, downloads the artifact, extracts the `.ipa`, and saves it in the Builder app's Documents/Builds folder.
7. Tap **Save / Share IPA** to export the generated IPA to Files or another supported destination.

The iPhone does not run Xcode itself. GitHub's macOS runner performs the compilation, as BuildBox describes in its README.

## GitHub setup

1. Create an existing **public or private** repository in the GitHub account you will connect, and initialize it with a README so it has a default branch. The default repository name in the app is `Website-To-IPA`; you can change it in the app.
2. Create a fine-grained personal access token that has access to that repository.
3. Give the token these repository permissions:
   - Metadata: Read-only
   - Contents: Read and write
   - Workflows: Read and write
   - Actions: Read and write
4. Enter the repository name and token in Website IPA Builder, then tap **Save Token Securely**. The token is stored in the iPhone Keychain.
5. Enter the app name and HTTPS website URL, choose an icon, and tap **Build IPA**.

The account owner is detected from the token, so the app only asks for the repository name. The repository can be public or private, but it must be owned by the connected account. The Builder will report a permission or repository error before starting the build if the GitHub API rejects access.

## Privacy and files

- The GitHub token stays in the iPhone Keychain.
- The website app template and reusable compiler workflow are committed to the selected repository.
- The website URL, app name, and compressed icon are sent as workflow inputs for that build.
- The generated IPA is downloaded into the Builder app's local `Documents/Builds` folder. It is not committed to the repository.
- Builds are unsigned, matching BuildBox's compile-only flow.

## Building the Builder app itself

The source project is built with XcodeGen. Run the repository's **Build Website IPA Builder App** workflow (`build-builder.yml`) to produce the Builder IPA. That workflow is only for compiling the Builder app itself; individual website builds are initialized automatically by the Builder app.

## Project files

```text
.github/workflows/build-builder.yml          # Builds the iPhone Builder app
.github/workflows/build.yml                  # Reusable website IPA compiler workflow template
BuilderApp/Sources/                           # SwiftUI Builder and GitHub API client
BuilderApp/Resources/                         # Embedded compiler workflow and website app template
BuilderApp/project.yml                        # XcodeGen spec, including ZIPFoundation
WebsiteApp/                                   # Website wrapper app source/template
```
