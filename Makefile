NAME := SEUsign
SCHEME := Feather
PLATFORMS := iphoneos maccatalyst

TMP := $(TMPDIR)/$(NAME)

.PHONY: all clean deps $(PLATFORMS)

all: $(PLATFORMS)

clean:
	rm -rf $(TMP)
	rm -rf packages
	rm -rf Payload

# The local install server signs its own certificate on the device, so the
# build no longer ships the revoked *.backloop.dev certificate.
deps:
	rm -rf deps || true
	mkdir -p deps


$(PLATFORMS): deps
	rm -rf _build

	@if [ "$@" = "iphoneos" ]; then \
		DEST="generic/platform=iOS"; \
	else \
		DEST="generic/platform=macOS,variant=Mac Catalyst"; \
	fi; \
	xcodebuild \
		-project Feather.xcodeproj \
		-scheme $(SCHEME) \
		-configuration Release \
		-destination "$$DEST" \
		-derivedDataPath $(TMP)/$@ \
		-skipPackagePluginValidation \
		CODE_SIGNING_ALLOWED=NO \
		ALWAYS_EMBED_SWIFT_STANDARD_LIBRARIES=NO

	mkdir -p _build/Payload
	cp -R _build/Applications/*.app _build/Payload/SEUsign.app
	chmod -R 0755 _build/Payload/SEUsign.app
	codesign --force --sign - --timestamp=none _build/Payload/SEUsign.app
	cp deps/* _build/Payload/SEUsign.app/ || true

	mkdir -p packages

	@if [ "$@" = "iphoneos" ]; then \
		ditto -c -k --sequesterRsrc --keepParent _build/Payload "packages/SEUsign.ipa"; \
	else \
		ditto -c -k --sequesterRsrc --keepParent _build/Payload/SEUsign.app "packages/SEUsign_Catalyst.zip"; \
	fi
