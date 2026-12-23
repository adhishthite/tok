# Tok website. Dev server: http://localhost:5179, production preview: http://localhost:5180
.PHONY: icons install clean check format lint typecheck test dev build preview

install:
	bun install

# Copies the app icon from the asset catalog. Run it after `make icon` at the repository root.
APPICON := ../Resources/Assets.xcassets/AppIcon.appiconset
icons:
	cp ../Resources/TokIcon.svg public/favicon.svg
	cp $(APPICON)/icon_32x32@2x.png public/favicon.png
	cp $(APPICON)/icon_256x256@2x.png public/tok-icon.png
	cp $(APPICON)/icon_512x512@2x.png public/tok-icon-1024.png
	sips --cropToHeightWidth 824 824 $(APPICON)/icon_512x512@2x.png --out public/apple-touch-icon.png >/dev/null
	sips --resampleHeightWidth 180 180 public/apple-touch-icon.png >/dev/null

clean:
	rm -rf dist node_modules/.vite

node_modules: package.json bun.lock
	bun install --frozen-lockfile
	@touch node_modules

lint: node_modules
	bun run lint

format: node_modules
	bun run format

typecheck: node_modules
	bun run typecheck

test: node_modules
	bun run test

check: lint typecheck test build

dev: node_modules
	bun run dev

build: node_modules
	bun run build

preview: build
	bun run preview
