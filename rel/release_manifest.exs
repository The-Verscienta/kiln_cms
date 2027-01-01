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
%{
  "1.19.0" => %{
    # No rollback_to: 1.18.1 can't read a signing key accepted on 1.19.0, so
    # it would publish unsigned. Going back is a person's decision.
    operator_action: [
      "Before upgrading, list every proxy in TRUSTED_PROXIES, private ones included, and set TRUSTED_PROXY_HEADER if the proxy writes another header than X-Forwarded-For",
      "If visitors connect to Kiln directly and KILN_SCANNER_BLOCKING is on, set TRUSTED_PROXIES=none",
      "If Kiln generated the RSA signing key, save GET /api/provenance/public-key outside the database before upgrading",
      "Once every node is upgraded, compare the key id that KilnCMS.Release.trust_provenance_rsa_key/0 prints with that saved copy, and accept the key with trust_provenance_rsa_key/1 only if they match; if they differ or there is no copy, mount a key of your own instead",
      "After the key is accepted, or a key of your own is mounted, run KilnCMS.Release.repair_formatted_values/0, fire all content again with KilnCMS.Firing.Sweep.run/0, and purge /api/provenance/* at the CDN",
      "Replace any credential that failed deliveries may have stored in earlier error messages",
      "Check public custom fields that copy a private field, and form confirmation emails that use [field:...] tokens",
      "Search the logs for media files whose public copy could not be deleted, and delete them",
      "Upgrade with the media volumes mounted, keep media on a volume that lasts, and let the S3 credentials read the public bucket",
      "Under KILN_CRYPTO_PROFILE=pq_required, check who receives form notifications, and set KILN_PUSH_PAYLOAD=full or KILN_WORKFLOW_MAIL_CONTENTS=full to keep the earlier texts",
      "Set CHALLENGE_FORMS=false if site admins may not add a human-verification provider of their own",
      "Add media_maintenance to your own Oban queues list, if you keep one",
      "Remove a TLS 1.2 override on the mailer from config/project.exs",
      "Before anyone adds a File upload field, set up ClamAV, qpdf 11.10 or newer, private storage and human verification",
      "Allow outbound HTTPS to the hosts of the sites' app icons",
      "Check the log for 'erasure backfill canceled paid membership' and cancel those subscriptions at the payment provider",
      "Export federation_deliveries first if you want to keep rows older than 30 days",
      "Save an admin allowlist that waits for confirmation again, and pass socket_ip in scripts that confirm one",
      "Commit an up-to-date config/project.lock if your overlay has its own dependencies",
      "Coming from 1.10 or earlier, step through a release from 1.12.0 to 1.15.1 and drain the mail and default queues there"
    ]
  },
  "1.19.1" => %{
    # No rollback_to: 1.19.0 can't read a mail key generated or accepted here,
    # and sends mail unsigned. No auto_apply: with `signing_key: :dkim` content
    # is served unsigned until a person settles the key.
    operator_action: [
      "With several sites, set KILN_CONSOLE_HOST before you rotate the mail key, without holding the upgrade back for it: without it the key can't be rotated, and people can download only one site's data at a time",
      "If content is signed with the mail key (signing_key: :dkim), save GET /api/provenance/public-key outside the database before upgrading",
      "If Kiln stores the mail signing key, rotate it on /editor/mail once every node is upgraded, publish the new DNS record, and delete the old record after a few days, or at once if the key may have been taken",
      "If content is signed with the mail key, retire or revoke the old key after rotating it; to keep a key instead, or for a file or variable, compare the id that KilnCMS.Release.trust_dkim_key/0 prints with your published DNS record or an older saved copy, check that a file or variable shown is the one you set, and accept it with trust_dkim_key/1 only if they match",
      "After that, and coming from a release before 1.19.0, have Kiln make its second signing key with KilnCMS.Provenance.GenerateMlDsaKeyWorker.perform(%Oban.Job{}) before you fire content again",
      "Only then fire all content again with KilnCMS.Firing.Sweep.run/0, and purge /api/provenance/* at the CDN"
    ]
  },
  "1.20.0" => %{
    # No rollback_to: about ten minutes after boot the webhook URLs are only
    # encrypted (#2794), 1.19 finds none and switches the endpoints off. Going
    # back needs KilnCMS.Webhooks.UrlBackfill.revert/0 first, which an updater
    # that swaps the image does not run.
    operator_action: [
      "Before the first new node starts, and again before rolling back, check that no mail job queued before 1.11 is waiting (docs/releasing.md, Account mail that names its account)",
      "During a rolling deploy, don't add a webhook or change its URL until every node is upgraded",
      "If the rolling deploy takes longer than ten minutes, build with config :kiln_cms, :webhook_url_backfill_on_boot, false, and run KilnCMS.Webhooks.UrlBackfill.run/0 once the last old node has stopped",
      "If a database backup or dump from before the upgrade, or from its first ten minutes, may have been read, regenerate webhook URLs that are credentials (Slack, Teams, Discord, Zapier) at the provider and save them on the endpoints",
      "After upgrading a staging clone, scrub it again: earlier scrubs kept production's webhook URLs",
      "Before rolling back, run KilnCMS.Webhooks.UrlBackfill.revert/0 as the last step before switching the image",
      "In overlay code, read a webhook URL with KilnCMS.CMS.WebhookEndpoint.url/1, and don't filter or sort endpoints by url",
      "Rename an overlay or plugin field type called business_hours: the name is Kiln's own now"
    ]
  }
}
