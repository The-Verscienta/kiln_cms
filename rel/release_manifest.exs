# What each release declares for its release manifest: the signed document an
# updater reads before it upgrades a site (ADR 0121). `mix kiln.release.manifest`
# builds the manifest from this file and the release's CHANGELOG.md section,
# and `.github/workflows/release.yml` attests it to the image.
#
# The format, and what each key means, is in `Kiln.Release.Manifest`'s
# moduledoc. `docs/releasing.md` ("The release manifest") says when to write
# an entry. In short:
#
#     "1.19.0" => %{
#       # What an operator must DO beyond swapping the image, one line each.
#       # [] says "nothing". A minor or major release must say one or the
#       # other, or the release build fails. A patch may leave it out.
#       operator_action: ["Add the readback queue if you keep your own Oban queues list"],
#
#       # The versions an updater may return to by swapping the image back.
#       # Written from this release's "Rolling back past ..." notes. Leave it
#       # out when unsure: no entry means no automatic way back.
#       rollback_to: ">= 1.18.0 and < 1.19.0"
#     },
#     "1.19.1" => %{
#       # Only for a patch that is a security fix and asks nothing of the
#       # operator: may be applied unattended to every earlier patch of its
#       # minor, six hours after release. Or %{from: "...", delay_hours: 1}.
#       auto_apply: true,
#       rollback_to: ">= 1.19.0 and < 1.19.1"
#     }
#
# This file is read as data: literal maps, lists, strings, atoms, numbers and
# booleans only. Keep the entries of the current and the previous minor; older
# ones can go.
%{}
