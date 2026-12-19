#!/usr/bin/env ruby
# Manual authoring tool: add / edit / delete / list posts by hand, via
# $EDITOR on a markdown-with-frontmatter file, sharing the exact same
# content-block + PostWriter path as the migration scripts. No network, no
# server -- runs entirely as a local CLI, so none of the admin-server CSRF/
# binding concerns apply.

require 'json'
require 'time'
require 'fileutils'
require 'tmpdir'
require 'set'
require 'securerandom'
require 'shellwords'
require 'stringio'
require 'tempfile'
require 'digest'
require_relative '../lib/post_writer'
require_relative '../lib/post_versions'
require_relative '../lib/atomic_write'
require_relative '../lib/mastodon_poster'
require_relative '../lib/bluesky_poster'
require_relative '../lib/site_config'
require_relative '../lib/markdown_parser'
require_relative '../lib/markdown_writer'
require_relative '../lib/link_card'
require_relative '../lib/media_dimensions'
require_relative '../lib/heic_converter'
require_relative '../lib/video_probe'
require_relative '../lib/video_remuxer'
require_relative '../lib/embed_lookup'
require_relative '../lib/file_size'
require_relative '../lib/slug'
require_relative '../lib/translations'
require_relative '../lib/auto_translate'
require_relative '../lib/content_type'
require_relative '../lib/post_text'
require_relative '../lib/search_query'
require_relative '../lib/search_index'
require_relative '../lib/post_address'
require_relative '../lib/address_guard'
require_relative '../lib/path_safety'
require_relative '../lib/series'
require_relative '../lib/publishing'
require_relative '../lib/run_lock'
require_relative '../lib/publish_slots'
require_relative '../lib/path_glob'
require_relative '../lib/tui'
require_relative '../lib/site_header'
require_relative '../lib/qr_code'
require_relative '../lib/preview_server'
require_relative '../lib/i18n'
require_relative '../lib/version'
require_relative '../lib/incoming_path'

# A script that ASKS has to flush before it blocks. stdout is block
# buffered whenever it is not a terminal, so `cmd | tee log`, `cmd > log`
# and every wrapper that captures output leaves the question sitting in
# the buffer while the process waits for an answer to it. Reproduced on
# the import wizard: at the confirmation gate the log was 0 bytes -- and
# that gate is deliberately built so the answer IS a number from the
# preview, which was in the buffer too. All 1499 bytes arrived when the
# process finally exited.
$stdout.sync = true


SiteConfig.use_site_timezone!

def t(key, **vars)
  I18n.t(key, **vars)
end

ROOT = File.expand_path('..', __dir__)
CONTENT_DIR = File.join(ROOT, 'content.nosync', 'posts')
MEDIA_DIR = File.join(ROOT, 'media.nosync')
# Where a bare filename is looked for: <root>/incoming/, the one
# directory a separate upload account can write to, and where a phone
# sends what it wants published.
INCOMING_DIR = File.join(ROOT, 'incoming')
TRASH_DIR = File.join(ROOT, 'trash')
SITE_BASE_URL = ENV['SITE_BASE_URL'] || SiteConfig.get('site', 'base_url')
# Optional (`get`, not `fetch`) so the wizard header degrades quietly
# instead of aborting the whole CLI over a config field it only wants
# to display, not require.
SITE_SHORT_NAME = SiteConfig.get('site', 'short_name')
SITE_DESCRIPTION = SiteConfig.get('site', 'description')

DRAFT = 'draft'
PUBLISHED = 'published'

def draft?(post)
  post['state'] == DRAFT
end

# The preview address is protected by a random token: the draft text does
# physically sit on the public site (otherwise it couldn't be opened from an
# iPad, which is the whole reason this exists), but it can't be guessed or
# reached from anywhere else. The build also adds noindex to it.
def draft_url(post)
  "#{SITE_BASE_URL.to_s.chomp('/')}#{draft_path(post)}"
end

def published_url(slug, year, page: false)
  "#{SITE_BASE_URL.to_s.chomp('/')}#{published_path(slug, year, page: page)}"
end

# The site-relative halves, split off so the local-preview hint below can
# put the SAME page under a different origin. Split rather than derived by
# string surgery on the finished URL: a base_url that itself contained
# "/posts/" would make that surgery cut in the wrong place.
def draft_path(post)
  "/draft/#{post['draft_token']}/#{post['slug']}/"
end

# A translation's draft is the post's own, under the root of its language:
# every language but the site's own is built under /<code>/
# (build/languages.rb), the draft's token and slug with it.
def translation_draft_path(post, lang)
  "/#{lang}#{draft_path(post)}"
end

# A page is served at the root, without a year -- so every message built
# from a year told the author about an address the site never answered at,
# and a rename recorded a redirect from one.
def published_path(slug, year, page: false)
  page ? "/#{slug}/" : "/posts/#{year}/#{slug}/"
end

# An install that never answered "where does this go?" still carries the
# template's address, so every URL printed above says example.com -- a
# domain the author does not own and cannot open. doctor already names
# this state (base_url_placeholder) and the two have to agree on what
# counts as it, hence the same literal comparison.
PLACEHOLDER_BASE_URL = 'https://example.com'

def placeholder_base_url?
  SITE_BASE_URL.to_s.chomp('/') == PLACEHOLDER_BASE_URL
end

# `./blog.sh preview` serves the build on 8000 unless told otherwise. The
# number is repeated here rather than shared with that command on purpose:
# what this prints is the address of the DEFAULT invocation, which is the
# one the hint is telling somebody to run.
LOCAL_PREVIEW_PORT = 8000

# Printed under a preview or a publish line, and only where the canonical
# address is still the template's: on a real site that address IS the
# answer, and a second one under every post would be noise.
# "Goes nowhere yet" only where that is true: a site deploying into a
# local directory with the template's address still in site.yml was told
# its web went nowhere, right after the deploy (second trial, 25. 9. 2026).
def puts_local_preview_hint(site_path)
  return unless placeholder_base_url?

  key = deploys_somewhere? ? 'cli.local_preview_hint_deployed' : 'cli.local_preview_hint'
  puts Tui.paint(t(key, url: "http://localhost:#{LOCAL_PREVIEW_PORT}#{site_path}"), :dim)
end

# An unset DEPLOY_BACKEND is Surfer, as DeployBackend.pick and doctor read
# it -- looked up by name it was nothing, and a publish that had just
# uploaded said the site went nowhere (fleet, 26. 9. 2026).
def deploys_somewhere?
  Publishing.deploys_somewhere?
end

# --- frontmatter ------------------------------------------------------
#
# Both directions of the markdown round-trip live in lib/: text -> blocks
# in lib/markdown_parser.rb (shared with build_blog.rb), blocks -> markdown
# in lib/markdown_writer.rb (used by `blog.sh edit` below). What stays here
# is authoring validation tied specifically to this CLI.

FRONTMATTER_KEYS = %w[title tags type date pinned hero page unlisted series series_part toc
                      link link_title link_description].freeze
# Read by `add <file>` alone. On every other route -- the wizard, edit --
# the key would be accepted and do nothing, which is the one thing the
# unknown-key rule below exists to prevent; so it is unknown there.
FILE_ONLY_FRONTMATTER_KEYS = %w[publish receipt edits base lang].freeze
# What an edit decides: every key the editor shows in the header, and the
# few the save computes on purpose (the address history, the state). Any
# other key the post carries is kept as it was -- see edit_post.
# receipt_warnings describe the text as it arrived from the phone; an edit
# replaces that text, and the receipt kept warning about a picture the post
# no longer had (review of the carry-all, 27. 9. 2026).
EDIT_DECIDES = (FRONTMATTER_KEYS - %w[link link_title link_description] +
                %w[slug state content source former_slugs redirect_from unpublished_from receipt_warnings]).freeze

# What the site does with lead images when a post says nothing. Read here
# so the header can show a post's effective answer rather than a blank.
SITE_HERO = SiteConfig.get('layout', 'hero', default: false)

# A key the parser doesn't know is silently dropped -- `pined: true` would
# do nothing at all and never say so. Every key the author typed is checked
# against the list above, and an unknown one stops the save while the text
# is still recoverable (the editor buffer holds it).
# A command-line argument, labelled with the encoding it actually is.
#
# Ruby tags ARGV with the encoding the environment declares, and with LANG
# unset that is ASCII-8BIT -- which is `docker exec` without -e LANG, and
# cron, and systemd, and launchd. The bytes are the UTF-8 the shell sent
# either way; only the label is wrong, and the label is what makes
# unicode_normalize refuse to touch them.
#
# force_encoding, not encode: nothing is being converted, a mislabelled
# string is being labelled correctly. An argument that really is not UTF-8
# keeps its bytes and fails its own comparison, which is the honest
# outcome for a name no post can have.
def utf8(value)
  value.to_s.dup.force_encoding(Encoding::UTF_8)
end

def abort_on_unknown_frontmatter(meta, interactive: true, extra: [])
  known = FRONTMATTER_KEYS + extra
  unknown = meta.keys.reject { |k| known.include?(k.to_s) }
  return if unknown.empty?

  # A key that IS read somewhere -- by add <file> -- deserves to be told
  # where, not listed among typos.
  file_only = unknown.select { |k| FILE_ONLY_FRONTMATTER_KEYS.include?(k.to_s) }
  refuse('unknown_frontmatter_key', t('cli.publish_key_file_only', keys: file_only.join(', '))) if file_only.any?

  # Two endings for one refusal. The editor route can promise "your text
  # is kept, see below" because it prints the text underneath; with a
  # file there is nothing below, and the file is still on disk anyway --
  # so the promise was both empty and beside the point.
  key = interactive ? 'cli.unknown_frontmatter_key' : 'cli.unknown_frontmatter_key_file'
  refuse('unknown_frontmatter_key', t(key, keys: unknown.join(', '), known: FRONTMATTER_KEYS.join(', ')))
end

# `unlisted` and `page` are NOT read with this: they decide whether a post
# is exposed, and PostAddress.flag? is the loose rule the build judges them
# by. Answering the same question two ways is how an edit turned a hidden
# post public. `pinned`, `hero` and `toc` stay strict on purpose -- a typo
# that fails to pin or fails to draw a table of contents costs nothing.
# "true"/"yes"/"1" are all true, everything else false -- a frontmatter
# value is text the author typed, not a YAML boolean.
def truthy_frontmatter?(value)
  %w[true yes 1].include?(value.to_s.strip.downcase)
end

# Text pasted into the editor along with its own header hides underneath
# the one already prepared: parse_frontmatter treats the first (empty)
# header as the real one and everything else as body. No title is produced
# then, and the slug is derived from the text's first eight words instead --
# exactly how a cheat-sheet-titled post once ended up with a slug like
# "title-markdown-cheat-sheet-tags".
def frontmatter_key_line?(line)
  (FRONTMATTER_KEYS + FILE_ONLY_FRONTMATTER_KEYS).any? { |k| line.to_s.strip.start_with?("#{k}:") }
end

def frontmatter_in_body?(body)
  lines = body.to_s.lstrip.split("\n")
  return false if lines.empty?

  # Either the pasted header is complete including its separators, or the
  # leading one got lost during paste and the body starts right at a key --
  # same failure mode as the cheat-sheet slug example above.
  start = lines.first.strip == '---' ? 1 : 0
  return false if start.zero? && !frontmatter_key_line?(lines.first)

  finish = lines[start, 12].to_a.index { |l| l.strip == '---' }
  return false unless finish

  lines[start, finish].to_a.any? { |l| frontmatter_key_line?(l) }
end

def abort_on_double_frontmatter(body)
  return unless frontmatter_in_body?(body)

  refuse('double_frontmatter', t('cli.double_frontmatter_error'))
end

# Pauses so a still-in-transit photo (e.g. being SFTP'd into incoming/ from
# an iPad/iPhone while the post is being written away from the Mac) can
# actually arrive before the post gets written -- loops, re-checking after
# each Enter, until every missing source exists or the author types the
# cancel word.
def wait_for_missing_images(missing)
  return if missing.empty?

  loop do
    pending = missing.reject { |src| File.exist?(src) }
    return if pending.empty?

    puts t('cli.missing_images_wait', count: pending.size)
    pending.each { |src| puts "  - #{src}" }
    print t('cli.missing_images_prompt', cancel_word: t('cli.cancel_word'))
    input = $stdin.gets
    # nil is EOF, not an empty answer: a closed stdin (a piped run whose
    # input ran out, an SSH session that timed out) can never deliver the
    # files, and re-checking it in a tight loop only burns a CPU core until
    # someone kills the process. Give up instead.
    abort t('cli.missing_images_eof') if input.nil?

    abort t('cli.cancelled_nothing_saved') if input.strip.downcase == t('cli.cancel_word')
  end
end

# Deletes each source image that was actually copied this run, but only if it
# came from incoming/ -- that's a disposable SFTP staging area, so once a
# photo has been copied into media/ its incoming/ copy is just clutter
# (keeping incoming/ empty makes it obvious which uploads are still pending).
# Sources outside incoming/ (e.g. a normal Mac path) are the author's own
# files and are never touched.
#
# extra_sources: originals a HEIC conversion consumed. Their converted
# stand-ins are what media_files points at (a temp path, never touched
# here), but the staged .heic was used up exactly like a directly-copied
# photo -- in converted form -- so the same "empty incoming/ means nothing
# pending" rule applies to it.
def cleanup_incoming(media_files, extra_sources = [])
  left = []
  incoming_root = begin
    File.realpath(INCOMING_DIR)
  rescue SystemCallError
    # No incoming/ at all: nothing here came out of it, so there is
    # nothing to tidy and certainly nothing to delete.
    return
  end
  (media_files.keys + extra_sources).each do |src|
    next unless src

    expanded = File.expand_path(src)
    next unless File.exist?(expanded)
    # ⚠️ Where the file REALLY is, not what its path spells. A string
    # prefix does not follow symlinks, so a link inside incoming/ --
    # `ln -s ~/Pictures incoming/fotky`, which is exactly how somebody
    # stops copying their photos twice -- made every original behind it
    # pass this guard. The archive then deleted the author's own
    # pictures, outside incoming/, having only ever been asked to tidy up
    # after itself. The directory is resolved rather than the file: a
    # photo that is itself a symlink is still the author's to keep.
    parent = begin
      File.realpath(File.dirname(expanded))
    rescue SystemCallError
      next
    end
    next unless parent == incoming_root || parent.start_with?("#{incoming_root}/")

    begin
      File.delete(expanded)
    rescue SystemCallError
      # Deleting needs write permission on the DIRECTORY, not on the file,
      # so an incoming/ owned by whoever uploads into it (a separate SFTP
      # account is the usual arrangement) refuses this to the account that
      # runs the CLI. The comment at the call site has always said this
      # must not abort a save that already succeeded -- it now does not.
      left << File.basename(expanded)
    end
  end
  return if left.empty?

  # Said out loud rather than swallowed: "an empty incoming/ means nothing
  # is pending" is the whole point of the tidying, and a file left behind
  # quietly makes that untrue.
  warn t('cli.incoming_not_cleaned', files: left.join(', '))
end

# Converts -- or refuses -- HEIC photos among the freshly attached media,
# by media.convert_heic in config/site.yml. Runs after
# wait_for_missing_images (the files provably exist) and before
# fill_image_dimensions, so a converted photo is measured as the JPEG the
# page will actually serve and reserves layout space like any other image.
# Detection is by content, so a HEIC smuggled in as .jpg is caught too.
#
# Refusal is the default and aborts BEFORE anything is copied or deleted:
# a HEIC on the page would show as a broken image everywhere but Safari,
# and the author's text survives the abort in the editor buffer. Returns
# the original files a successful conversion consumed, for
# cleanup_incoming.
def convert_heic_attachments(blocks, media_files)
  heic = media_files.keys.select { |src| src && HeicConverter.heic?(src) }
  return [] if heic.empty?

  names = heic.map { |src| File.basename(src) }.join(', ')
  command = HeicConverter.suggested_command(heic.first)
  unless SiteConfig.get('media', 'convert_heic', default: false) == true
    refuse('heic_unsupported', t('cli.heic_refused', files: names, command: command))
  end

  tool = HeicConverter.tool
  refuse('heic_no_tool', t('cli.heic_no_tool', files: names, command: command)) unless tool

  # One temp dir per process, removed at exit: the converted files must
  # outlive this pass (PostWriter copies them much later in the save).
  @heic_tmpdir ||= begin
    dir = Dir.mktmpdir('blog-sh-heic')
    at_exit { FileUtils.remove_entry(dir) if Dir.exist?(dir) }
    dir
  end

  heic.map do |src|
    filename = media_files[src]
    target = "#{File.basename(filename, '.*')}.jpg"
    dest = File.join(@heic_tmpdir, target)
    unless HeicConverter.convert(src, dest)
      refuse('heic_convert_failed', t('cli.heic_convert_failed', file: File.basename(src), tool: tool[0],
                                        command: HeicConverter.suggested_command(src)))
    end

    media_files.delete(src)
    media_files[dest] = target
    # The blocks already reference the pre-conversion filename (NN.heic);
    # the number is kept, only the extension follows the real bytes.
    blocks.each do |b|
      media = (b['media'] || []).first
      media['url'] = target if media && media['url'] == filename
    end
    puts t('cli.heic_converted', file: File.basename(src), target: target, tool: tool[0])
    src
  end
end

# Refuses a file the deploy could never place, at the one moment the author
# can still do something about it. Runs right after the HEIC pass, so the
# bytes measured are the bytes the page will carry, and -- like that pass --
# before anything is copied: the abort leaves the source where it is and the
# text in the editor buffer.
#
# Saving with a warning and refusing at deploy time would be the worse pair
# of halves: the post is on the site's list, the announcement for a
# scheduled one is already public, and the fix is only available to whoever
# is watching the deploy. One limit for every backend, so this is the same
# answer wherever the site is hosted -- see lib/file_size.rb.
#
# Only what this save brings in. A file already sitting in the post's media
# directory was accepted once; re-refusing it would lock an old post out of
# editing, and the deploy names it there instead.
def check_attachment_sizes(media_files, names = {})
  # The SOURCE name, like the HEIC refusal uses: media_files maps to the
  # stored name (01.pdf), which the author has never seen and cannot act on.
  # And after a conversion or a repack the source is ours as well, so
  # `names` maps it back to what the author attached.
  sized = media_files.filter_map do |src, _filename|
    next unless src && File.exist?(src)

    [names[src] || File.basename(src), File.size(src)]
  end
  return if sized.empty?

  limit = ->(bytes) { FileSize.human(bytes) }
  describe = ->(list) { list.map { |(name, bytes)| "#{name} (#{limit.call(bytes)})" }.join(', ') }

  hard = sized.select { |(_, bytes)| FileSize.classify(bytes) == :hard }
  refuse('media_too_large', t('cli.media_too_large', files: describe.call(hard), limit: limit.call(FileSize::HARD_LIMIT))) if hard.any?

  soft = sized.select { |(_, bytes)| FileSize.classify(bytes) == :soft }
  puts t('cli.media_large', files: describe.call(soft), limit: limit.call(FileSize::HARD_LIMIT)) if soft.any?
end

# Two things about a video decide whether a reader sees it, and neither is
# visible to the person attaching it: the codec inside, and the container
# around it. A phone records HEVC in a QuickTime .mov by default, so this
# is the ordinary case, not an exotic one.
#
# Said out loud, never refused. HEVC is not HEIC: a HEIC photo displays in
# Safari and nowhere else, while HEVC plays in the large majority of
# browsers -- refusing it would take away a video most readers could
# watch. The size limit already stops the genuinely undeployable files,
# and on real phone footage the two overlap almost completely (the one
# HEVC clip in the sample this was measured on was also the only one over
# 100 MB). What was missing was a sentence while the author can still act.
#
# One message per file, not two: an HEVC .mov is both, and the transcode
# below lands in .mp4 anyway, so saying "repack it" next to "re-encode it"
# would only offer a command that keeps the codec.
# ⚠️ `names` maps a file this pass is about back to the name the AUTHOR
# gave it. A repack replaces the source path with a temp file called
# 01.mp4, and every notice printed after it then talked about a name
# nobody outside the engine has ever seen -- while offering a command to
# run on it.
def check_video_playback(media_files, names = {})
  hevc = []
  quicktime = []
  tail_index = []
  media_files.each_key do |src|
    next unless src && File.exist?(src) && MarkdownParser.video_path?(src)

    shown = names[src] || File.basename(src)
    if VideoProbe.hevc?(src)
      hevc << shown
    elsif File.extname(src).downcase == '.mov'
      quicktime << shown
    # Only asked of a file the two above have nothing to say about: the
    # repack they already recommend moves the index as well, and a third
    # sentence about the same file would be a third command to weigh.
    # nil is "not a movie I can read", which is not a fault to report.
    elsif VideoProbe.faststart?(src) == false
      tail_index << shown
    end
  end
  hevc.uniq!
  quicktime.uniq!
  tail_index.uniq!

  # The command names a real file, the way the HEIC refusal does -- a
  # placeholder is one more thing to get wrong at the moment someone is
  # already annoyed. ffmpeg is not on a Mac by default (unlike sips), so
  # the message says where to get it.
  puts t('cli.video_hevc', files: hevc.join(', '), command: transcode_command(hevc.first)) if hevc.any?
  puts t('cli.video_quicktime', files: quicktime.join(', '), command: remux_command(quicktime.first)) if quicktime.any?
  return if tail_index.empty?

  puts t('cli.video_tail_index', files: tail_index.join(', '),
                                 command: remux_command(tail_index.first))
end

# Repacks the videos among the freshly attached media so their index sits
# at the front and their container is the one every browser takes, by
# media.remux_video in config/site.yml. Runs before check_video_playback,
# so a file this fixed is not then complained about, and before
# fill_image_dimensions, so what gets measured is the file the page will
# carry.
#
# Off by default, and a failure is never a refusal -- see lib/video_remuxer.rb
# for both reasons. Returns the original files a successful repack consumed,
# for cleanup_incoming, exactly as the HEIC pass does.
def remux_video_attachments(blocks, media_files, renamed = {})
  return [] unless SiteConfig.get('media', 'remux_video', default: false) == true

  candidates = media_files.keys.select do |src|
    next false unless src && File.exist?(src) && MarkdownParser.video_path?(src)

    File.extname(src).downcase == '.mov' || VideoProbe.faststart?(src) == false
  end
  return [] if candidates.empty?

  unless VideoRemuxer.available?
    puts t('cli.video_remux_no_tool', files: candidates.map { |src| File.basename(src) }.join(', '))
    return []
  end

  @remux_tmpdir ||= begin
    dir = Dir.mktmpdir('blog-sh-remux')
    at_exit { FileUtils.remove_entry(dir) if Dir.exist?(dir) }
    dir
  end

  candidates.filter_map do |src|
    filename = media_files[src]
    target = mp4_name(filename)
    dest = File.join(@remux_tmpdir, target)
    unless VideoRemuxer.remux(src, dest)
      # Said, not refused: the video still plays for nearly everybody, and
      # the sentence is the one the author would have had anyway.
      #
      # ⚠️ The command names the file the AUTHOR has -- IMG_4821.mov and
      # IMG_4821.mp4 -- not the engine's 01.mov. They have never seen the
      # second name and cannot type it at a file they do not have.
      puts t('cli.video_remux_failed', file: File.basename(src),
                                       command: VideoRemuxer.suggested_command(src, mp4_name(File.basename(src))))
      next nil
    end

    media_files.delete(src)
    media_files[dest] = target
    # The number the media list gave the file is kept; only the extension
    # follows the bytes -- and the blocks have to be told, or the markdown
    # goes on naming a file the post no longer has.
    blocks.each do |b|
      media = (b['media'] || []).first
      media['url'] = target if media && media['url'] == filename
    end
    puts t('cli.video_remuxed', file: File.basename(src), target: target)
    renamed[dest] = File.basename(src)
    src
  end
end

# The one thing writing a post does over the network, and it is asked once
# per embed: Funkwhale and Bandcamp are the two platforms whose player
# address their page address does not contain (see lib/embed_lookup.rb).
# The answer is stored in the post, so an edit never asks again and the
# build stays offline.
#
# A failure is a sentence, not an abort. Writing a post on a train has to
# end with a saved post: what is missing is a player, and the block still
# carries the address, so the page links it and re-saving retries.
def resolve_embed_lookups(blocks)
  pending = blocks.select { |block| Embed.needs_lookup?(block) }
  return if pending.empty?

  pending.each do |block|
    # Said before the call, not after: it can take seconds against a slow
    # instance, and silence would be indistinguishable from a hang.
    puts t('cli.embed_lookup_working', url: block['url'])
    next if EmbedLookup.resolve(block)

    puts t('cli.embed_lookup_failed', url: block['url'])
  end
end

# Both carry +faststart, because both write a new file anyway and the
# index may as well land at the front of it. A recorder has to write that
# index last; a reader who waits for it waits for the whole download.
def transcode_command(name)
  "ffmpeg -i #{name.to_s.shellescape} -c:v libx264 -crf 23 -c:a copy " \
    "-movflags +faststart #{mp4_name(name).shellescape}"
end

def remux_command(name)
  "ffmpeg -i #{name.to_s.shellescape} -c copy -movflags +faststart #{mp4_name(name).shellescape}"
end

# ⚠️ Never the name it was handed. An HEVC video already in an .mp4 --
# which is what a phone records when it is not writing .mov -- turned into
# `ffmpeg -i klip.mp4 … klip.mp4`, and ffmpeg refuses to write its own
# input. The suffix is only added where it is needed, so the .mov case
# keeps the plain name it always had.
def mp4_name(name)
  base = File.basename(name.to_s, File.extname(name.to_s))
  File.extname(name.to_s).downcase == '.mp4' ? "#{base}-web.mp4" : "#{base}.mp4"
end

# --- editor round-trip -------------------------------------------------

# Where the text from the last editor session waits until the post it
# belongs to is safely on disk. The temp directory the editor works in is
# gone the moment edit_in_editor returns, but every check on what was
# typed -- a second frontmatter header, an image line without its blank
# lines, an unparseable date, a content-loss confirmation -- runs after
# that and aborts. Without this copy those aborts threw the article away.
EDITOR_BUFFER_PATH = File.join(ROOT, '.last-edit.md')

# What the buffer was written by, next to the buffer itself rather than
# inside it. A marker line in the .md would travel with the text into the
# post if someone recovered the file by hand, and this file has to survive
# being read by a human with an editor.
#
# It is what makes recovery safe rather than merely possible: text from an
# interrupted `edit <slug>` restored into an `add` would silently create a
# SECOND post instead of continuing the first, and nothing afterwards could
# tell the two apart.
EDITOR_BUFFER_META_PATH = File.join(ROOT, '.last-edit.meta')

def keep_editor_buffer(text, origin = nil)
  # Atomic, like every post write: this file is the only copy of what was
  # just typed, and a plain write that runs out of disk truncates the
  # PREVIOUS buffer to nothing -- while the notice below still says the
  # text is safe.
  AtomicWrite.write(EDITOR_BUFFER_PATH, text)
  File.chmod(0o600, EDITOR_BUFFER_PATH)
  return unless origin

  AtomicWrite.write(EDITOR_BUFFER_META_PATH, JSON.generate(origin.merge('saved_at' => Time.now.iso8601)))
  File.chmod(0o600, EDITOR_BUFFER_META_PATH)
rescue SystemCallError
  nil # a buffer we can't write is not a reason to refuse the save
end

def discard_editor_buffer
  [EDITOR_BUFFER_PATH, EDITOR_BUFFER_META_PATH].each { |path| File.delete(path) if File.exist?(path) }
rescue SystemCallError
  nil
end

def editor_buffer_origin
  return nil unless File.exist?(EDITOR_BUFFER_META_PATH)

  JSON.parse(File.read(EDITOR_BUFFER_META_PATH, encoding: 'utf-8'))
rescue StandardError
  nil # an unreadable marker means "unknown origin", not a broken CLI
end

# Asked at the start of `add`/`edit`, before this session's editor can
# overwrite the buffer. Returns the text to open the editor with, or nil
# for "start from the usual template".
#
# The buffer has been written since the very first version of this file --
# what was missing was anyone ever offering it back. The engine said "your
# text is in .last-edit.md", and the author then had to copy it out by
# hand before the next add/edit overwrote it. Real use found that friction
# the hard way: a save aborted on a missing attachment, and a whole post
# had to be reassembled from a file the CLI was about to overwrite.
#
# No blank-Enter default anywhere here: every branch is an explicit key, so
# a stray return can neither restore old text into a new post nor throw
# away the only copy of something.
def offer_editor_buffer(kind, slug = nil, year = nil)
  text = read_editor_buffer
  return nil unless text

  origin = editor_buffer_origin
  # The year counts only while two posts share the slug: a lone post may
  # have moved years since, and a buffer from before carries none. A
  # translation's slug carries its language (`pilot@en`).
  matches = origin && origin['kind'] == kind && origin['slug'].to_s == slug.to_s &&
            (year.nil? || origin['year'].nil? || origin['year'] == year ||
             years_holding(slug.to_s.split('@').first).size < 2)

  puts
  puts describe_editor_buffer(text, origin)
  # A buffer from a different operation is NOT offered for restoring: this
  # is the whole reason the marker file exists. Naming the command that
  # would restore it turns a refusal into directions.
  puts t('cli.buffer_belongs_elsewhere', command: buffer_command(origin)) unless matches

  loop do
    key = Tui.key_choice(t(matches ? 'cli.buffer_prompt' : 'cli.buffer_prompt_foreign'))
    case key
    when 'r'
      next puts(t('cli.buffer_belongs_elsewhere', command: buffer_command(origin))) unless matches

      puts t('cli.buffer_restored')
      return text
    when 'd'
      discard_editor_buffer
      puts t('cli.buffer_discarded')
      return nil
    when 'c'
      puts t('cli.buffer_kept_for_now', path: EDITOR_BUFFER_PATH)
      return nil
    else
      # A piped run has nothing more to say: continue rather than loop on
      # an empty stdin forever, and say what that means for the buffer.
      unless Tui.interactive?
        puts t('cli.buffer_kept_for_now', path: EDITOR_BUFFER_PATH)
        return nil
      end
    end
  end
end

def read_editor_buffer
  return nil unless File.exist?(EDITOR_BUFFER_PATH)

  text = File.read(EDITOR_BUFFER_PATH, encoding: 'utf-8')
  text.strip.empty? ? nil : text
rescue SystemCallError
  nil
end

# The first line that isn't frontmatter, so the author recognises the text
# without having to open the file -- a buffer is identified by what it says,
# not by its size.
def describe_editor_buffer(text, origin)
  lines = text.lines.map(&:chomp)
  preview = lines.find { |line| !line.strip.empty? && line.strip != '---' && !line.match?(/\A\w+:/) }
  when_saved = begin
    Time.parse(origin['saved_at']).getlocal.strftime(t('date_time_format'))
  rescue StandardError
    nil
  end
  t('cli.buffer_found',
    what: buffer_command(origin),
    when: when_saved ? t('cli.buffer_found_when', time: when_saved) : '',
    lines: lines.size,
    preview: preview.to_s.strip[0, 60])
end

def buffer_command(origin)
  case origin && origin['kind']
  when 'add' then './blog.sh add'
  when 'edit'
    shared = origin['year'] && years_holding(origin['slug']).size > 1
    "./blog.sh edit #{"#{origin['year']}/" if shared}#{origin['slug']}"
  when 'translate'
    slug, lang = origin['slug'].to_s.split('@')
    shared = origin['year'] && years_holding(slug).size > 1
    "./blog.sh translate #{"#{origin['year']}/" if shared}#{slug} --lang #{lang}"
  else t('cli.buffer_unknown_origin')
  end
end

# Says where the text is if the process ends with the buffer still there.
# Every successful save discards it first, so this only speaks up when the
# post did not make it to disk -- whichever of the many aborts (or a
# Ctrl-C) got in the way, without each of them having to know about it.
def arm_editor_buffer_notice
  return if @editor_buffer_notice_armed

  @editor_buffer_notice_armed = true
  at_exit do
    # Existing is not enough -- an empty file is not a rescued post, and
    # promising one that isn't there is worse than saying nothing.
    warn t('cli.editor_buffer_kept', path: EDITOR_BUFFER_PATH) if File.size?(EDITOR_BUFFER_PATH)
  end
end

# untouched: what else an untouched editor hands back. A buffer that went
# in carrying `//` notes never returns the bytes it went in with -- the
# notes are dropped on the way out -- so `translate`, which opens with the
# original as notes, got an empty template back, kept THAT as rescued
# text, said "your text was not lost", and had the next `add` ask about
# five lines starting with nothing (fleet trial, 8. 10. 2026).
def edit_in_editor(initial_content, hint_comment, origin = nil, untouched: [])
  text = editor_round_trip(initial_content, hint_comment)
  # An editor closed on an untouched template has nothing worth keeping --
  # and writing it anyway would overwrite a buffer the author had just been
  # told was still there. Opening `add` to look at something, changing your
  # mind and quitting must not be how an interrupted post gets lost.
  if text != initial_content && !untouched.include?(text)
    keep_editor_buffer(text, origin)
    arm_editor_buffer_notice
  end
  text
end

def editor_round_trip(initial_content, hint_comment)
  Dir.mktmpdir do |dir|
    path = File.join(dir, 'post.md')
    File.write(path, "#{hint_comment}#{initial_content}")
    # The default nano wraps on the screen only (--softwrap --atblanks) and
    # writes a paragraph as the one line it is. A line break nano puts in
    # has to guess at what the blanks around it meant: kept, a double space
    # it broke at is two blanks at the end of a line, markdown's hard break
    # in the middle of a sentence (#73); trimmed, a word ending in a
    # backslash ("d8-\") ends the line with the other hard break and loses
    # the backslash; and a long list item or quote line goes on unmarked,
    # into the prose. Not breaking the line leaves nothing to guess.
    # --trimblanks stays for ^J, which still breaks lines when asked to,
    # where the double space is the likelier of the two (fleet over 1.11.1).
    # An $EDITOR set to nothing is not set: taken as an editor, it split to
    # no words and the post's own file was run as the command (fleet over
    # 1.11.1).
    own = [ENV['EDITOR'], ENV['VISUAL']].map { |e| e.to_s.strip }.find { |e| !e.empty? }
    # Which nano it is decides the switches (lib/default_editor.rb): pico,
    # which macOS now calls nano, took the GNU ones for file names.
    require_relative '../lib/default_editor'
    editor = own || DefaultEditor.argv.join(' ')
    ok = system(*Shellwords.split(editor), path)
    # The long switches postdate the old GNU nano Apple shipped for years --
    # when the *default* editor rejects them, retry with the one switch every
    # nano knows (-w: do not break lines), and only then bare nano. A user's
    # own $EDITOR gets no second-guessing.
    ok ||= own.nil? && (system(*DefaultEditor::PLAIN, path) || system('nano', path))
    unless ok
      abort(t('cli.editor_failed', editor: editor))
    end
    strip_editor_notes(File.read(path, encoding: 'utf-8'))
  end
end

# Removes the guide block and the author's own `//` notes -- OUTSIDE fenced
# code only.
#
# This used to be two gsubs over the whole file. `//` opens a comment in
# half the languages anyone would paste into a ```js fence, so saving a post
# deleted those lines from the code sample; the content-loss guard counts
# block TYPES, so a code block that merely lost lines looked untouched. The
# `<!--` one was worse: written `/m` and non-greedy, it ate everything up to
# the next `-->` anywhere in the post, prose and fence boundaries included.
# Editing such a post -- changing only its title -- was enough to lose them.
#
# Line-based rather than regex-based on purpose: every line that is not a
# note is passed through byte for byte, so nothing else can be reshaped by
# accident.
def strip_editor_notes(text)
  kept = []
  # The LENGTH of the run that opened the current block, or nil outside one.
  # This used to be a boolean flipped by any line starting with ```, which
  # counts parity rather than matching CommonMark's rule that a fence closes
  # only on a run at least as long as the one that opened it. MarkdownWriter
  # relies on that rule -- fence_for wraps a sample containing ``` in a
  # four-backtick fence -- so the two inner ``` lines of a perfectly
  # ordinary post about markdown flipped the tracker back to "outside", and
  # every // line between them was deleted as an author's note. Which is
  # exactly what the comment above says this function exists to prevent.
  fence = nil
  in_comment = false

  text.each_line do |line|
    run = line.lstrip[/\A`{3,}/]&.length
    if fence
      # A closing fence carries nothing after it; an opening one may carry
      # an info string (```js), which is why the tail is checked here only.
      fence = nil if run && run >= fence && line.lstrip[run..].to_s.strip.empty?
      kept << line
      next
    end
    if run
      fence = run
      kept << line
      next
    end
    if in_comment
      in_comment = false if line.include?('-->')
      next
    end
    if line.start_with?('<!--')
      in_comment = true unless line.include?('-->')
      next
    end
    # The one line starting with // that is content rather than an
    # instruction: it marks where the teaser stops and the body begins, so
    # the rule that keeps notes out of posts must not eat it. Matched
    # against the parser's own pattern rather than a second copy of the
    # string -- two definitions of the same marker is one too many.
    if MarkdownParser::TEASER_END_RE.match?(line.strip)
      kept << line
      next
    end
    next if line.start_with?('//')

    kept << line
  end

  kept.join
end

# Full syntax reference. The in-editor hint just links to it, so the hint
# doesn't bloat and can't drift from what the parser actually supports.
# A generated page (build_blog.rb, CHEAT_SHEET_PATH), not a post -- it can't
# be deleted or unpublished through blog.sh, it exists for as long as
# templates/markdown-cheat-sheet.<lang>.md does (localized by site.lang,
# falling back to English -- see cheat_sheet_source in build_blog.rb).
CHEAT_SHEET_URL = "#{SITE_BASE_URL.to_s.chomp('/')}/markdown/".freeze

FRONTMATTER_HINT = t('cli.frontmatter_hint', cheat_sheet_url: CHEAT_SHEET_URL)

# No `date:` line: publishing time now comes from exactly one of two
# places -- "now" at the moment of publish, or the schedule dialog's own
# date prompt -- so showing a third, editable date in the frontmatter
# would just be a confusing extra path to the same decision. The parser
# still honors a `date:` line if someone types one in by hand (backdating
# an import, say); this only stops the template from suggesting it.
# The value the `hero:` line should show, or nil for "don't offer the key".
# A post that carries the field keeps it visible whatever the site does:
# the header is what the save is rebuilt from, so a line left out is a
# field deleted -- and this one arrived in a release where it was neither
# in the header nor in the list of fields a save carries over, which meant
# editing a post silently gave it back the site's answer.
def hero_frontmatter_value(post)
  own = post.key?('hero') ? truthy_frontmatter?(post['hero']) : nil
  return own unless own.nil?

  SITE_HERO ? true : nil
end

# A LINK CARD is the block a link post opens with -- the address it is
# about, drawn as a card above whatever the post says about it. It has
# never had a markdown form: the writer dropped it, so `edit` on such a
# post offered to lose it, and `add <file>` could not make one at all.
# That is why the release posts of this project stopped being link posts
# after 1.3 -- the tool changed, not the intent.
#
# It lives in the FRONT MATTER rather than in the body, because it is a
# property of the post and not a paragraph of it -- and because a
# paragraph that is nothing but a link already means something else: an
# ordinary link in ordinary prose, which round-trips exactly as it is.
# Taking that shape for a card would have made the two indistinguishable.
LINK_CARD_KEYS = %w[link link_title link_description].freeze

# What a card may point at: a whole web address, or one rooted at this
# site.
#
# The second shape is not a convenience -- the engine WRITES it. `check
# --repair` rewrites a relative link to the address it means (Repair's
# rewrite_link, through PostAddress.path), and when that link is the
# card the post opens with, the card comes out as `/posts/2026/slug/`.
# With only the http shape accepted here, every later `edit` of that post
# died on this line: the header `edit` had just built was handed straight
# back to it and refused, blaming the author for a value they never typed
# and the engine had produced. The build renders it (safe_href passes a
# schemeless address through untouched) and `check` verifies it against
# the archive, which is more than an http address gets without --online.
#
# One slash, and the character after it is neither a slash nor a
# backslash: `//host/path` and `/\host/path` read as this site to the eye
# and as another host entirely to the browser. Nothing the engine writes
# has that shape, and the card is the one link on a post that carries no
# words of its own to be judged by.
LINK_CARD_URL_RE = %r{\Ahttps?://\S+\z|\A/(?![/\\])\S*\z}i

# The block the front matter asks for, or nil. Refuses rather than guesses:
# an address that is not one would render a card linking nowhere, and a
# title or description with no address behind it is a line somebody
# expected to see and will not.
def link_card_from_frontmatter(meta)
  url = meta['link'].to_s.strip
  title = meta['link_title'].to_s.strip
  description = meta['link_description'].to_s.strip
  if url.empty?
    return nil if title.empty? && description.empty?

    refuse('bad_link', t('cli.link_without_url'))
  end
  refuse('bad_link', t('cli.link_not_http', url: url)) unless url.match?(LINK_CARD_URL_RE)

  block = { 'type' => 'link', 'url' => url }
  block['title'] = title unless title.empty?
  block['description'] = description unless description.empty?
  block
end

# The card a post opens with, taken off the front of its content -- and
# only off the front. A link block further down came from an import and
# has no place in the header; it stays in the body, where the save's
# content-loss guard still asks before markdown drops it.
def split_link_card(content)
  LinkCard.split(content)
end

# A value on its way into the line-based front matter, made safe to put
# there: every run of whitespace becomes one space. The text is not
# damaged in any way a reader would notice -- a card description is a
# sentence or two -- and the alternative is a header that means something
# other than what the post says.
def one_header_line(value)
  value.to_s.gsub(/\s+/, ' ').strip
end

PAGE_TYPE = 'page'

# `type: page` is how a page is written, because that is how it is thought
# about: a page is a kind of post, not a flag on one. Inside it stays the
# `page` field, and the content TYPE stays derived -- a page never appears
# in a /type/ listing, so it has no use for one.
#
# `page: true` is still read, so pages written before this keep working
# and an import that sets the field needs no translation.
def frontmatter_type_and_page(meta)
  type = meta['type'].to_s.strip
  return [nil, true] if type.casecmp(PAGE_TYPE).zero?

  [type.empty? ? nil : type, PostAddress.flag?(meta['page'])]
end

# The tag list as one frontmatter line, and back off it.
#
# The comma is both the separator and a character a tag may legitimately
# contain, so a tag with one in it came back as TWO tags on the next save
# -- no warning, no confirmation, and no way back through the CLI. Six
# posts in the author's own live archive carry such a tag.
#
# Quoted on the way out only when it has to be: the line is a thing people
# edit by hand, and `tags: kolo, vylety` must stay that. On the way in a
# quoted run is one tag whatever is inside it, and everything else splits
# on commas exactly as before.
def tags_to_frontmatter(tags)
  Array(tags).map do |tag|
    text = tag.to_s.strip
    text.include?(',') ? %("#{text.gsub('"', '\\"')}") : text
  end.join(', ')
end

def tags_from_frontmatter(value)
  # The brackets come off the WHOLE line before the walk and off each tag
  # after it, because both spellings turn up: `[foto, cesty]` out of YAML
  # habit, and `[foto], [cesty]` from somebody who bracketed each one. With
  # only the second strip, the first spelling kept the opening bracket on
  # the first tag and the closing one on the last -- `tags: [release, foto]`
  # filed a post under "[release" and "foto]". The writer page has done both
  # for as long as it existed (write/app.js, gone in 1.11), and this is the
  # line that had been missing on this side.
  text = value.to_s.strip.gsub(/\A\[|\]\z/, '')
  tags = []
  current = +''
  in_quotes = false
  i = 0
  # Walked rather than split on a regex: with an alternation, `[^,]+`
  # matches from the space before an opening quote and the quoted branch
  # never gets a look in. A dozen lines that are obviously right beat
  # three that are nearly.
  while i < text.length
    char = text[i]
    if in_quotes && char == '\\' && text[i + 1] == '"'
      current << '"'
      i += 2
      next
    elsif char == '"'
      in_quotes = !in_quotes
    elsif char == ',' && !in_quotes
      tags << current.strip
      current = +''
    else
      current << char
    end
    i += 1
  end
  tags << current.strip
  # ⚠️ A hash and a bracket come off. The header is not YAML and takes a
  # value literally, so `tags: [release]` filed a post under a tag CALLED
  # "[release]" -- which reads as a bug in the blog rather than in what was
  # typed, and did exactly that on this project's own site. The two
  # spellings people arrive with are the YAML habit (`[a, b]`) and the
  # social habit (`#foto`).
  #
  # Each bracket is taken off on its own rather than as a matched pair: a
  # tag in the middle of `[a, b]` has neither, the first has only the
  # opening one and the last only the closing one, and a rule that demands
  # both left exactly those two carrying punctuation into the archive.
  tags.map { |tag| tag.sub(/\A#/, '').gsub(/\A\[|\]\z/, '').gsub(/\A["']|["']\z/, '').strip }
      .reject(&:empty?)
end

def build_frontmatter(title:, tags:, type:, pinned: nil, hero: nil, page: nil,
                      unlisted: nil, series: nil, series_part: nil, toc: nil,
                      link: nil, link_title: nil, link_description: nil)
  lines = ['---']
  lines << "title: #{title}"
  lines << "tags: #{tags}"
  # Written out whenever the post has a card, so that saving cannot drop
  # one: this header is what the post is rebuilt from, and a key left off
  # it is a field deleted.
  #
  # ⚠️ One line each, whatever the post carries. This header is read line
  # by line and split on the first colon -- it is not YAML, so there is no
  # quoting to fall back on. An imported card whose description has a
  # newline in it (Tumblr and Bluesky store the OpenGraph text as it came)
  # would have written its second line as a header key of its own:
  # "tags: film" in a description silently becomes the post's tags, and a
  # line the parser does not know makes the post unsaveable until somebody
  # deletes it by hand.
  lines << "link: #{one_header_line(link)}" unless link.nil?
  lines << "link_title: #{one_header_line(link_title)}" unless link_title.nil?
  lines << "link_description: #{one_header_line(link_description)}" unless link_description.nil?
  # A page says so on the type line, which is where somebody looks to find
  # out what kind of thing they are editing -- and it is the only line it
  # needs, since a page's content type is never used.
  lines << "type: #{page ? PAGE_TYPE : type}" if page || type
  # Only shown when the post already carries it: a key that appears on
  # every new post would suggest pinning is part of writing one, when it
  # is a decision about an existing post.
  lines << "pinned: #{pinned}" unless pinned.nil?
  # Same rule, one reason further: the site-wide layout.hero already
  # decides this for every post, so the line is worth showing only where
  # it can actually be acted on -- a site that uses heroes, or a post that
  # has already said something of its own.
  lines << "hero: #{hero}" unless hero.nil?
  # Same rule as the pin: shown with its current value so the state can be
  # read as well as changed, and left off a draft that has not claimed it
  # -- a draft is unlisted already, by being a draft.
  lines << "unlisted: #{unlisted}" unless unlisted.nil?
  lines << "series: #{series}" unless series.nil?
  lines << "series_part: #{series_part}" unless series_part.nil?
  lines << "toc: #{toc}" unless toc.nil?
  lines << '---'
  "#{lines.join("\n")}\n\n"
end

# --- Mastodon comments -----------------------------------------------------

# Sends the "reply here to comment" announcement (a Mastodon toot or a
# Bluesky post, whichever network the site configured -- see
# SiteConfig.comment_network) and returns the post fields to store, or
# nil (e.g. when SITE_BASE_URL or the network's token isn't set). Never
# raises: a failed announcement must not block publishing the post
# itself. Composition and dispatch live in lib/publishing.rb, shared
# with the scheduled-publish cron.
def announce_post(post, year:, date:, force: false, defer: false)
  # An unlisted post is not announced, and force does not open this door the
  # way it opens the backdating one. The whole point of `unlisted` is a post
  # that exists at its address for the handful of people you send the link
  # to: it is out of the listings, the feeds, the sitemap and the search
  # index, and putting its URL into a public timeline undoes all four in one
  # go. There is no half-measure worth having here -- an announcement cannot
  # be taken back once a server has it, so the rule is the same whether the
  # post is published by hand or by cron, which has nobody to ask.
  #
  # To announce such a post, take the flag off first. That is one edit, and
  # it makes the decision explicit rather than a side effect of publishing.
  if Publishing.unlisted?(post)
    warn t('cli.unlisted_no_toot')
    return nil
  end

  if SITE_BASE_URL.to_s.empty?
    warn t('cli.base_url_missing_toot')
    return nil
  end

  # The one path that used to say nothing. Publishing.announce is a `case`
  # over the configured network, so with neither section it matched no
  # branch and returned nil -- and the callers, which cannot tell "did not
  # try" from "tried and failed", printed "Failed to send the toot (see
  # above)" over an empty screen. A reader who has just filled in an
  # instance and a token believes the config and starts reading the
  # engine's source instead, which is exactly what the first person to hit
  # this did. The reason is knowable here, so it gets said here.
  if SiteConfig.comment_network.nil?
    warn t('cli.no_network_toot')
    return nil
  end

  if !force && !Publishing.within_recency_window?(date)
    warn t('cli.backdated_no_toot')
    return nil
  end

  # defer: everything above has been asked and checked, and what is handed
  # back is the sending itself -- for publish, which sends it once the page
  # is live (see Publishing::ANNOUNCE_PENDING).
  sending = -> { Tui.spinner(t('cli.announcing')) { Publishing.announce(post, year: year) } }
  defer ? sending : sending.call
end

# --- commands ------------------------------------------------------------

# The middle of `add`: a finished piece of markdown in, a post on disk out.
#
# Shared by the wizard and by `add <file>`, because the two differ only at
# their ENDS -- the wizard opens an editor before this and asks what to do
# after it; the argument form reads a file and prints what it made. Between
# those, twenty-one steps that are the same work, and a second copy of them
# is a second place for the slug rules, the collision loop and the post's
# own shape to drift.
#
# Returns the path written, or nil when there was nothing to write.
def compose_post(raw, suggested, interactive:, also_consume: [], confined: false, extra_keys: [])
  meta, body = MarkdownParser.parse_frontmatter(raw)
  abort_on_double_frontmatter(body)
  abort_on_unknown_frontmatter(meta, interactive: interactive, extra: extra_keys)

  if body.strip.empty?
    discard_editor_buffer if interactive
    # Said once. With a file the caller gets the same refusal from
    # add_from_file, which can name the file the empty body was in --
    # this one only knows that an editor was closed on nothing.
    if interactive
      warn t('cli.empty_content')
      warn ''
    end
    return nil
  end

  date = meta['date'].to_s.empty? ? Time.now : parse_frontmatter_date!(meta['date'], interactive: interactive)
  title = meta['title'].to_s.empty? ? nil : meta['title']
  tags = tags_from_frontmatter(meta['tags'])
  type, page = frontmatter_type_and_page(meta)

  blocks, media_files, missing = begin
    MarkdownParser.parse_body(body, nil, incoming_dir: INCOMING_DIR, confined: confined)
  rescue MarkdownParser::Rejected => e
    # Markdown the parser cannot turn into blocks: a picture sharing a
    # paragraph with a sentence, a video with no caption. A person gets
    # this on stderr and can fix it; a phone gets it here, as an object,
    # or it gets a blank screen and no post.
    refuse('bad_markdown', e.message)
  rescue MarkdownParser::ConfinedPath => e
    # The whole post is refused, not the picture. Somebody who sent this
    # asked for a file they are not entitled to, and writing the words
    # around it would be answering half of what they asked.
    refuse('bad_reference', t('cli.bad_reference', reference: e.reference))
  end
  # With an argument this must not wait: wait_for_missing_images refuses
  # on EOF but BLOCKS on a tty, and a command that promises never to ask
  # cannot hang on one. The list it would have printed is printed by the
  # refusal instead, and nothing is written.
  if interactive
    wait_for_missing_images(missing)
  elsif missing.any?
    # Names, not the full paths. Every one of them expands to
    # <incoming>/<name>, so spelling the directory out on each line and
    # then saying "upload them to <the same directory>" filled the screen
    # with one repeated string and buried the only part that differs.
    refuse('missing_images', t('cli.add_file_missing_images',
                               files: missing.map { |m| File.basename(m) }.join(', '), dir: INCOMING_DIR))
  end
  # A RECEIPT is a name the sender mints for one send and writes into the
  # markdown: the apps do, and so did the /write/ page until 1.11. It is
  # how a delivery that reached this machine twice -- the pipe broke after
  # the bytes and before the answer, and the app tried again -- is one
  # post and not two (PostWriter.receipts). The page also read its answer
  # back from a file the build wrote under that name; that file went with
  # the page.
  #
  # Sixteen hex characters, checked: it came from outside and is kept in
  # the post, and until 1.11 it was also a filename on the site -- a name
  # from outside that is not checked is a path from outside.
  receipt = meta['receipt'].to_s.strip
  refuse('bad_receipt', t('cli.receipt_shape')) unless receipt.empty? || PathSafety.hex_token?(receipt)

  # In front of the body, because that is where a link post's card belongs
  # and because the title, when the post has none, is lifted off it.
  card = link_card_from_frontmatter(meta)
  blocks.unshift(card) if card
  heic_consumed = convert_heic_attachments(blocks, media_files)
  video_names = {}
  heic_consumed += remux_video_attachments(blocks, media_files, video_names)
  check_attachment_sizes(media_files, video_names)
  check_video_playback(media_files, video_names)
  resolve_embed_lookups(blocks)
  fill_image_dimensions(blocks, media_files)

  slug_source = title || (blocks.find { |b| b['type'] == 'text' } || {})['text']
  slug = Slug.slugify(slug_source.to_s.split(/\s+/).first(8).join(' '))
  # Eight words is a readability cap, not a length one: a post whose first
  # words are a long URL slugifies into a single enormous token, and the
  # write then died with a raw ENAMETOOLONG backtrace -- after the media
  # directory had been created, leaving it orphaned. rename_post has
  # capped by bytes all along; this is the same limit, cut on a word
  # boundary where there is one.
  if slug.bytesize > 200
    slug = slug[0, 200]
    slug = slug.sub(/-[^-]*\z/, '') if slug.rindex('-')&.>(120)
    slug = slug.sub(/-+\z/, '')
  end
  slug = "post-#{date.to_i}" if slug.empty?

  # An existing <year>/<slug>.json would be replaced wholesale by
  # PostWriter.write -- same path, so the build's duplicate check never
  # sees a second file. A new post whose title happens to match an old
  # one gets a numeric suffix instead of eating it (and with it the
  # media directory, which is keyed by year/slug too).
  #
  # The media directory counts as taken too, even with no post owning it:
  # a leftover media.nosync/<year>/<slug>/ (a post deleted by hand, or an
  # earlier save that died mid-way) would otherwise take this post's
  # photos -- PostWriter skips a copy whose destination name already
  # exists, while the source in incoming/ is cleaned up regardless, so the
  # new photo ended up nowhere and the post showed the old one.
  base_slug = slug
  serial = 2
  # The address as well as the file: a new post is a draft, served under
  # its token, but the day it publishes it takes /posts/<year>/<slug>/ --
  # and a post whose FILE sits in another year can already be served
  # there. Walking on to the next serial is the whole fix; nobody has to
  # be told, because the name was never promised to anyone yet.
  # A slug another year holds is taken too: the two addresses would differ,
  # but every command names a post by its slug.
  elsewhere = years_holding(base_slug) - [date.year.to_s]
  while years_holding(slug).any? ||
        Dir.exist?(File.join(MEDIA_DIR, date.year.to_s, slug)) ||
        AddressGuard.occupant({ 'slug' => slug, 'date' => date.iso8601 },
                              content_dir: CONTENT_DIR, slug: slug)
    slug = "#{base_slug}-#{serial}"
    serial += 1
  end
  warn t('cli.slug_taken_elsewhere', slug: base_slug, years: elsewhere.join(', '), new: slug) if elsewhere.any?

  # `add` never publishes directly any more: it always creates a draft only
  # visible through a hidden preview address, and publishing is a separate,
  # deliberate decision (draft_decision_loop). The Mastodon toot is therefore
  # only sent alongside that decision -- it used to go out immediately at
  # creation, which doesn't make sense for drafts.
  post = {
    'slug' => slug,
    'title' => title,
    'date' => date.iso8601,
    'created_at' => (meta['date'].to_s.empty? ? date : suggested).iso8601,
    'state' => DRAFT,
    'draft_token' => SecureRandom.hex(8),
    'tags' => tags,
    'content' => blocks,
    'source' => { 'platform' => 'manual' }
  }
  post['type'] = type if type
  post['receipt'] = receipt unless receipt.to_s.empty?
  # Was not read here at all before: a page could only be made by editing
  # one into existence, never by writing one.
  post['page'] = true if page
  post['pinned'] = true if truthy_frontmatter?(meta['pinned'])
  post['unlisted'] = true if PostAddress.flag?(meta['unlisted'])
  # The same four keys edit_post persists, under the same rules -- the
  # editor template offers them here too, and a key the editor offers must
  # not vanish on the first save only to start working on the second. The
  # series name is written as typed (its address slug is derived at build
  # time), the part is an integer override for out-of-order publishing,
  # and hero/toc are presence-based: only stored where they carry an
  # opinion of their own.
  post['series'] = meta['series'].to_s.strip unless meta['series'].to_s.strip.empty?
  part = Series.part_number(meta['series_part'])
  post['series_part'] = part if part
  # Said out loud rather than swallowed. A number that could not be read
  # used to vanish without a word, and the post then sat in the series
  # wherever its date put it -- which is the one thing the author was
  # writing the number to prevent. Not a refusal: the post itself is fine,
  # and `add --json` carries what the save complained about back to the
  # phone in `warnings` (stderr is folded into that list).
  warn t('cli.series_part_unreadable', value: meta['series_part'].to_s.strip) if part.nil? &&
                                                                                !meta['series_part'].to_s.strip.empty?
  # Both stored as typed. The template a new post opens with carries no
  # `hero:` line at all -- there is no post yet whose answer it could show
  # -- so a hero line in this header was written by hand, in whichever
  # direction it points, and dropping the ones that happened to agree with
  # layout.hero lost `hero: false` on every ordinary site. edit_post keeps
  # it now too; the difference there is that its header offers the line
  # pre-filled, and only THAT value is read as silence.
  post['hero'] = truthy_frontmatter?(meta['hero']) if meta.key?('hero') && !meta['hero'].to_s.strip.empty?
  post['toc'] = truthy_frontmatter?(meta['toc']) if meta.key?('toc') && !meta['toc'].to_s.strip.empty?

  # The slug was settled before the editor opened, when nobody yet knew
  # whether this would be a page -- and a page is served at the root, where
  # the year in the file name buys it nothing. Walk on to the next serial
  # now that the answer is in, so that the write below never has to refuse.
  if PostAddress.page?(post)
    base = post['slug']
    serial = 2
    while AddressGuard.occupant(post, content_dir: CONTENT_DIR, slug: post['slug'])
      post['slug'] = "#{base}-#{serial}"
      serial += 1
    end
  end

  path = PostWriter.write(post, media_files: media_files)
  # ⚠️ Only when the editor put it there. With a file argument the buffer
  # belongs to somebody ELSE's unfinished article in another session, and
  # discarding it here would lose their text silently -- the interactive
  # path is safe only because the editor has just overwritten the buffer
  # with this very post.
  discard_editor_buffer if interactive
  # also_consume: the markdown file itself, when `add` was given one out of
  # incoming/. It was used up by this post exactly like a staged photo, and
  # "an empty incoming/ means nothing is pending" is only true if the thing
  # that made the post goes too -- otherwise every phone-written article
  # leaves its own source behind to look like unfinished business.
  cleanup_incoming(media_files, heic_consumed + also_consume)
  puts t('cli.wrote_draft', path: path) if interactive
  path
end

# A refusal a PROGRAM can read.
#
# `--json` is a contract with a caller that is not a person, and until now
# it held only when the run SUCCEEDED: every refusal printed prose on
# stderr and exited 1, so the caller learned that something was wrong and
# nothing whatever about what. scripts/receive.sh had to invent a code of
# its own for all of them alike (`add_failed`) and pass the prose through
# as a message -- a second set of rules describing the first, which is the
# shape this engine keeps trying not to grow.
#
# Raised rather than printed, because a refusal can happen deep inside
# `quietly`, where file descriptor 1 is pointed at /dev/null or at the
# capture file. Printing there would send the answer nowhere. The rescue
# sits in add_from_file, outside the redirection, which is also the only
# place that knows whether JSON was asked for.
class Refused < StandardError
  attr_reader :code, :data

  # Without the line ends a sentence for the terminal closes on: several
  # of them end "\n\n" to leave a blank line under themselves, and a
  # program was handed that as part of the message.
  def initialize(code, message, data = {})
    @code = code
    @data = data
    super(message.to_s.rstrip)
  end
end

# Set by add_from_file alone, so the wizard and every other route keep the
# prose-and-exit-1 they have always had.
JSON_REFUSALS = { enabled: false }

def refuse(code, message, data = {})
  raise Refused.new(code, message, data) if JSON_REFUSALS[:enabled]

  abort message
end

# `add <file>`: the same post-making as the wizard, with the markdown
# handed over instead of typed into an editor.
#
# The point is a route that never asks -- something a phone shortcut, a
# cron job or a script can call and know the answer from the exit code
# alone. So every question the wizard asks is either answered from the
# file or refused outright; none of them is allowed to sit and wait for a
# keypress that will never come.
#
# A draft unless the file says otherwise: it makes a draft exactly as
# typing it would, and putting it on the site stays a second, separate
# decision (`publish <slug> --yes`) -- unless the front matter carries
# `publish: yes`, the one thing a file may ask for that the wizard never
# could, because a post sent from a phone has no desk to come back to.
def add_from_file(source, json: false, confined: false)
  JSON_REFUSALS[:enabled] = json
  # The parser's own refusals with the rest: markdown it cannot turn into
  # blocks is `bad_markdown` whoever wrote the file.
  MarkdownParser::ANSWERS[:catchable] = json
  file = IncomingPath.resolve(source, INCOMING_DIR)
  refuse('not_found', t('cli.add_file_not_found', file: source)) if file.nil?
  # Said apart from "there is nothing there", because they send the
  # reader to different places: a directory, a link pointing nowhere or a
  # bare "." is a name that IS there and is not a file, and answering
  # that with "no such file" makes a person go looking for a typo in a
  # name that was right. File.symlink? as well as File.exist?, because
  # exist? follows the link and so answers false for a broken one -- the
  # very case where the name is plainly in `ls`.
  if (File.exist?(file) || File.symlink?(file)) && !File.file?(file)
    refuse('not_a_file', t('cli.add_file_not_a_file', file: file))
  end
  refuse('not_found', t('cli.add_file_not_found', file: source)) unless File.file?(file)

  raw = begin
    File.read(file, encoding: 'utf-8')
  rescue SystemCallError => e
    # Permissions, most often: incoming/ is written by a separate upload
    # account, so a file arriving mode 600 under another uid is an
    # ordinary Tuesday there. It ended the command with an Errno backtrace.
    refuse('unreadable', t('cli.add_file_unreadable', file: file, reason: e.message))
  end
  # A JPEG named .md, a Word document, anything half-transferred: caught
  # here, where the file can still be named, rather than as an encoding
  # error thrown from somewhere inside the markdown parser.
  refuse('not_text', t('cli.add_file_not_text', file: file)) unless raw.valid_encoding?
  # A file is read as the editor's buffer is: a line starting with // is a
  # note to oneself and does not reach the post, and neither does a comment
  # block. The cheat sheet every site publishes says so of any text, and
  # the editor has always done it -- while a note left in a file handed
  # over here was saved as a paragraph, and with `publish: yes` stood on
  # the public page (trial of a clean installation, 9. 10. 2026). A file
  # that holds nothing but notes is an empty one.
  raw = strip_editor_notes(raw)
  refuse('empty', t('cli.add_file_empty', file: file)) if raw.strip.empty?

  # created_at == date marks an auto-suggested date, the same contract the
  # wizard documents at length: with no `date:` line in the file, publish
  # is free to stamp the post with the moment it goes out rather than the
  # moment it was written. A file that names a date keeps it.
  suggested = Time.parse(Time.now.strftime('%Y-%m-%d %H:%M'))

  # Handed over whole. Whether it is actually deleted is cleanup_incoming's
  # decision, and only its: a file given by full path is the author's own
  # -- on a Mac quite possibly the only copy -- and that method already
  # refuses to touch anything outside incoming/. A second copy of the test
  # here read like extra care and was really a second place for the rule
  # to drift.
  # `publish: yes` in the front matter is the one thing a file may ask for
  # that the wizard never could: to go straight out, announcement and all,
  # the way `publish <slug> --yes` does at a desk. It is read here rather
  # than inside compose_post because compose_post writes a DRAFT and hands
  # back a path, and publishing is what happens to that path afterwards.
  # Absent, or anything but yes/true/1, means what it always meant: draft.
  meta, = MarkdownParser.parse_frontmatter(raw)
  publish = truthy_frontmatter?(meta['publish'])
  # A file that names the draft it edits is not a new post: see edit_from_file.
  return edit_from_file(file, raw, meta, json: json, confined: confined, publish: publish) unless meta['edits'].to_s.strip.empty?

  # `lang:` and `base:` belong to a file that is a new text for a post that
  # already exists, and the post is named by `edits:`. Without it there is
  # nothing to attach the text to, and what happened was the worst of the
  # answers: a post of its own, in the language the file named, with a
  # generated address -- an orphan beside the original, made without a word
  # (#79). Refused instead, naming the key that is missing.
  stray = %w[lang base].select { |key| !meta[key].to_s.strip.empty? }
  refuse('needs_edits', t('cli.add_needs_edits', keys: stray.join(' / '), file: file)) if stray.any?

  path, warnings = quietly(json, keep_stdout: true) do
    compose_post(raw, suggested, interactive: false, also_consume: [file], confined: confined,
                 extra_keys: FILE_ONLY_FRONTMATTER_KEYS)
  end
  # compose_post returns nil only for "there was nothing to write" (an
  # empty body under a frontmatter block); everything worse has aborted by
  # now. Exit 1 either way: nothing was written, and a caller that only
  # reads the status must not read that as success.
  refuse('empty', t('cli.add_file_empty', file: file)) if path.nil?

  # Until 1.11 these warnings were also written INTO a post that carried
  # a receipt, for the /write/ page to read back from public/write/r/.
  # The page is gone and an app reads them from the answer below, so the
  # post gains no key; edit and a re-import still drop one that an older
  # post carries (EDIT_DECIDES, PostWriter::IMPORT_DECIDES).
  report_added(path, warnings, json: json, publish: publish)
rescue Refused => e
  # Outside quietly, so file descriptor 1 is the caller's again. stderr
  # already carries whatever the run said on its way here; this is the one
  # line a program reads.
  #
  # ⚠️ And it leaves with 0. The answer is the object, which says
  # "ok":false and names the reason; the status answers the question the
  # object cannot -- whether an answer arrived at all. A non-zero one here
  # cost the caller the reason: iOS Shortcuts discards the output of a
  # remote command that failed, so every refusal a phone could meet came
  # back as a bare status and nothing else, exactly when the reason was
  # the whole point. Without --json nothing changes: a person at a
  # terminal gets prose on stderr and a non-zero status, as always.
  puts JSON.generate({ 'ok' => false, 'error' => e.code, 'message' => e.message }.merge(e.data))
  exit 0
end

# Runs a block with the terminal chatter put aside -- progress lines
# dropped, warnings collected and returned -- so `--json` can print a
# machine's answer and nothing else. Without json: it does nothing at all.
#
# An abort inside the block is the exception (literally): its message is
# the only thing anyone will ever see about the failure, so it is written
# back out to the real stderr on the way through rather than dying inside
# the capture.
# keep_stdout: whether what the block prints on stdout is a MESSAGE or
# just progress. Writing the post it is a message every time -- six of
# them exist (an attachment over the size limit, a video whose codec or
# container some browsers refuse, a HEIC that was converted), all of them
# things the author needs to hear, all of them written with `puts` and
# therefore thrown away when only stderr was kept: --json answered
# `warnings: []` to a run that had just said three things out loud.
# Building and deploying it is narration, and folding "Postaveno do…"
# into a warnings list would make the field useless by filling it.
def quietly(json, keep_stdout: false)
  return [yield, []] unless json

  # reopen, not `$stdout = StringIO.new`: the build and the deploy are
  # separate PROCESSES, and a child writes to file descriptor 1, which
  # knows nothing about a Ruby global. Swapping the object left every
  # progress line of the build in the middle of the JSON, so the answer
  # this flag exists to produce did not parse.
  #
  # Both streams land in one file, in the order they were said -- which
  # is the point of the sync below. $stderr is unbuffered and $stdout is
  # not, so without it a `warn` overtook a `puts` written before it and
  # the warnings list read back out of order: the note about a converted
  # photo turned up after the complaint that followed it.
  #
  # Nothing is dropped either way (reopening flushes what was buffered,
  # and that happens before the file is read below) -- the defect was
  # sequence, not loss.
  captured = Tempfile.new(['blogsh-warn', '.txt'])
  text = ''
  saved_out = $stdout.dup
  saved_err = $stderr.dup
  begin
    $stdout.reopen(keep_stdout ? captured.path : File::NULL, 'a')
    $stdout.sync = true
    $stderr.reopen(captured.path, 'a')
    result = yield
  ensure
    $stdout.reopen(saved_out)
    $stderr.reopen(saved_err)
    saved_out.close
    saved_err.close
    # Rescued because this runs in an ensure: a temp file that has gone
    # away (a /tmp sweeper, a full disk) would otherwise replace whatever
    # really happened -- including the abort being carried out through
    # here -- with a NameError on the last line of this method.
    text = begin
      File.read(captured.path, encoding: 'utf-8')
    rescue SystemCallError
      ''
    end
    captured.close!
    # An abort inside the block wrote its message in there, and that
    # message is the only thing anyone will ever learn about the failure.
    # Put it back where a person is looking rather than letting it die
    # inside the capture.
    $stderr.write(text) if $!
  end
  [result, text.scrub('').split("\n").map(&:strip).reject(&:empty?)]
end

# What `add <file>` says when it worked.
#
# The JSON shape is a promise to whatever called this, so it is written
# once, here, with every key always present -- a consumer that has to test
# for a missing key is a consumer that will one day guess wrong. `deploy`
# distinguishes a site that is already carrying the draft from one that
# owes an upload (Publishing leaves a .deploy-pending marker and the next
# scheduled run finishes it), because that is the difference between "open
# this URL now" and "open it shortly".
# What a PUBLISHED post looks like to a program: the six keys `publish
# --json` answers with, and the ones `add --json` answers with when the
# file asked to be published. Every key is always present -- a caller that
# has to test for a missing key is a caller writing its own parser.
#
# The draft answer is still built where it is printed, a few lines below,
# and deliberately: its `url` is the draft's preview address rather than
# the public one, and its `deploy` is what the rebuild it just ran
# returned rather than what the marker file says afterwards. Two shapes,
# one for a post that is out and one for a post that is not.
#
# The same keys every action answers with (acted_answer): `ok`, and when
# the post is dated. They were missing here and on the draft answer below
# -- so one command, `add <file> --json`, said three different sets of
# keys depending on what the file held, and a caller that knows success
# by `ok` did not know these two.
def post_answer(path, warnings)
  post = JSON.parse(File.read(path, encoding: 'utf-8'))
  {
    'ok' => true,
    'slug' => post['slug'],
    'path' => path,
    'state' => post['state'],
    'scheduled' => post['scheduled'] == true,
    'date' => draft?(post) && !post['scheduled'] ? nil : post_time!(post).iso8601,
    'url' => SITE_BASE_URL.to_s.empty? ? '' : published_url(post['slug'], post_time!(post).year,
                                                            page: PostAddress.page?(post)),
    'deploy' => File.exist?(Publishing::DEPLOY_PENDING) ? 'pending' : 'done',
    'warnings' => warnings
  }
end

# `add` of a file whose header says `edits: <slug>` saves it over that
# draft rather than making a new post -- the way the phone saves a draft
# it opened through `drafts --json`, and a way for any script to edit
# without the $EDITOR trick. The same save `edit` does (apply_post_edit),
# with every question turned into a refusal.
#
# Drafts only. A published post is live, announced and linked to; editing
# one is a decision for somebody at their desk, not a side effect of a
# file arriving.
#
# `base:` is the digest of the draft as it was when its text was handed
# out. When the draft has changed since -- edited at the desk, published
# by the scheduler -- the file is refused rather than saved over it: the
# phone would otherwise quietly undo whatever happened in between.
def edit_from_file(file, raw, meta, json:, confined:, publish:)
  slug = take_slug(meta['edits'].to_s.strip)
  # ask: false -- a file is handed over where nobody is at a keyboard, and
  # a slug that two years have used to open the picker here: a question in
  # prose, "Cancelled." and a status of 1 where an object was promised.
  path = PathSafety.safe_segment?(slug) ? find_post_path(slug, ask: false) : nil
  refuse('not_found', t('cli.edit_from_not_found', slug: slug)) unless path
  original_raw = File.read(path, encoding: 'utf-8')
  post = JSON.parse(original_raw)
  base = meta['base'].to_s.strip
  # A published post may be edited this way too, since 1.10: the app on a
  # phone is a desk now. It has to say which version it edited -- `base:`
  # is optional for a draft and required here, because the post is live
  # and a change made elsewhere in the meantime would be overwritten in
  # silence. The save rebuilds and deploys, as `edit` does at the desk.
  refuse('base_required', t('cli.edit_from_base_required', slug: slug)) if base.empty? && !draft?(post)
  # A translation may name what it was made from (translation_base) or, as
  # programs that asked before 1.12 do, the whole file.
  # A `lang:` naming no language is refused below as what it is, not here.
  lang_named = meta['lang'].to_s.strip.delete("'\"")
  same = base == Digest::SHA256.hexdigest(original_raw) ||
         (meta.key?('lang') && (lang_named.empty? || base == translation_base(post, lang_named)))
  refuse('changed', t('cli.edit_from_changed', slug: slug)) if !base.empty? && !same
  # `lang:` makes it a translation: the words of one language, not the post.
  # The LINE makes it one, not what the line holds: `lang:` with nothing
  # after it was read as no line at all, and what a program had written as
  # a translation was saved over the post's own text, with a success for
  # an answer. An empty code is no language this site has, and is refused
  # as one (translate_language!).
  if meta.key?('lang')
    refuse('base_required', t('cli.translate_base_required', slug: slug)) if base.empty?
    return translation_from_file(file, raw, meta, path, original_raw, post, json: json, confined: confined)
  end
  # A file that edits a post and carries no text is not an edit. Making a
  # post shorter is one -- the app showed the text and a person took a
  # paragraph out. But a file with nothing under its header is what an app
  # sends when the editor was saved empty, and what one that never loaded
  # the text would send, and neither is somebody deciding that a post
  # should have no title, no words and no pictures. It was taken for
  # exactly that: the post written empty, its pictures deleted past the
  # trash, the site deployed, and a success for an answer. The refusal is
  # the one `add` of a new file has always given an empty body, and
  # nothing is written. (A translation is another matter: an empty one
  # takes the language off the post, which is said where that is done.)
  _, body = MarkdownParser.parse_frontmatter(raw)
  # ...and only of a post that HAD a body. One that is a title and its
  # tags, or a link card -- which travels in the header -- has nothing
  # under the header to begin with, and a change to its title or its tags
  # from a file was refused as empty every time (third fleet, 10. 10. 2026).
  refuse('empty', t('cli.add_file_empty', file: file)) if body.to_s.strip.empty? && stored_body?(post)
  # `edits:` and `base:` stay in the text: they belong to the delivery, and
  # the save reads them as file-only keys, like `publish:` and `receipt:`.
  (new_path, _updated), warnings = quietly(json, keep_stdout: true) do
    apply_post_edit(slug, path, post, original_raw, raw, interactive: false, confined: confined,
                    extra_keys: FILE_ONLY_FRONTMATTER_KEYS, consume: [file], receipt: meta['receipt'])
  end
  report_added(new_path, warnings, json: json, publish: publish)
rescue Refused => e
  puts JSON.generate({ 'ok' => false, 'error' => e.code, 'message' => e.message }.merge(e.data))
  exit 0
end

# Whether a post's own text, as it is handed out, has anything under the
# header at all.
def stored_body?(post)
  !MarkdownParser.parse_frontmatter(edit_markdown_for(post, nil)).last.to_s.strip.empty?
rescue StandardError
  true
end

def report_added(path, warnings, json:, publish: false)
  post = JSON.parse(File.read(path, encoding: 'utf-8'))

  # `publish: yes` is the road `publish <slug> --yes` takes, and that road
  # refuses a post the site cannot show in every language it publishes.
  # This one went straight out: a file from the phone, on a two-language
  # site, published in one language without a word. It stays a draft here,
  # and says why and how to send it anyway -- the answer carries the
  # sentence, so the phone shows it too.
  missing = publish && !partial_allowed? ? missing_translations(post) : []
  if missing.any?
    kept = t('cli.add_publish_partial', slug: post['slug'], langs: missing.join(', '))
    # Into the answer under --json; said on the terminal otherwise, where
    # the other warnings of this run have already been said as they came.
    json ? warnings += [kept] : warn(Tui.paint(kept, :yellow))
    publish = false
  end

  if publish
    # The same road `publish <slug> --yes` takes -- date settled, the
    # announcement sent, the site rebuilt and deployed -- with its prose
    # silenced under --json exactly as the draft preview's is. asked: false
    # because there is nobody at this end to ask; a caller that wanted to
    # be asked would not have written publish: yes.
    # publish_draft hands back the path it published to -- the file moved,
    # because publishing keys a post by the date it was given, which can be
    # another year than the draft sat in -- and the answer describes the
    # post as it stands there. Whether the site carries it is what the
    # deploy-pending marker says: absent, the upload went through.
    begin
      moved, publish_warnings = quietly(json) do
        publish_draft(post['slug'], path: path, announce: true, asked: false)
      end
    rescue SystemExit => e
      # An abort deeper down -- the slug taken in the publishing year, and
      # the guard that refuses to write over it. Under --json that has to
      # be an object too, not prose on a discarded stderr and a bare 1.
      refuse('publish_refused', e.message.to_s)
    end
    warnings += publish_warnings
    path = moved if moved
    post = JSON.parse(File.read(path, encoding: 'utf-8'))
    puts JSON.pretty_generate(post_answer(path, warnings)) if json
    return
  end

  # Said out loud rather than swallowed: with no base_url there is no
  # address to give, so `url` below would be a bare /draft/… fragment
  # under a key that promises a URL. The draft dialog has always said
  # this; this route said nothing and handed the fragment over.
  no_base = SITE_BASE_URL.to_s.empty?
  warnings += [t('cli.base_url_missing_preview')] if no_base
  deployed, rebuild_warnings = quietly(json) { rebuild_and_deploy(t('cli.generating_preview')) }
  warnings += rebuild_warnings

  # A delivery that arrives a second time after the post was published
  # comes back pointing at that post: PostWriter hands the published file
  # over untouched rather than rewriting it into a draft. The draft answer
  # below cannot describe it. Its url is built from a draft token the post
  # no longer has -- "/draft//z-telefonu/", a link to nowhere -- and the
  # phone showed exactly that, under state "published", as if the retry had
  # put something new on the site.
  unless PostAddress.draft?(post)
    if json
      puts JSON.pretty_generate(post_answer(path, warnings))
    else
      puts t('cli.already_published', slug: post['slug'],
                                      url: published_url(post['slug'], post_time!(post).year,
                                                         page: PostAddress.page?(post)))
      puts
    end
    return
  end

  unless json
    puts t('cli.wrote_draft', path: path)
    # ⚠️ Only where there is a page at that address. The wizard prints
    # this from inside the draft dialog, which it reaches only after a
    # build that worked; printed unconditionally here it sent the author
    # to a preview the failed build never wrote, and the run still read
    # as if everything had gone well.
    if deployed && !no_base
      puts Tui.paint(t('cli.preview_label', url: draft_url(post)), :cyan)
    else
      warn t('cli.draft_saved_preview_pending', slug: post['slug'])
    end
    puts
    return
  end

  puts JSON.pretty_generate(
    'ok' => true,
    'slug' => post['slug'],
    'path' => path,
    'state' => post['state'],
    'scheduled' => post['scheduled'] == true,
    # nil for a plain draft, as everywhere (acted_answer).
    'date' => post['scheduled'] ? post_time!(post).iso8601 : nil,
    # An address only where there is one. A key called url whose value is
    # "/draft/ab12/x/" is worse than an empty one: a caller cannot tell a
    # deliberately relative answer from a hostless mistake.
    'url' => no_base ? '' : draft_url(post),
    'deploy' => deployed ? 'done' : 'pending',
    'warnings' => warnings
  )
end

def cmd_add
  # created_at == date is what marks a draft's date as auto-suggested
  # (see publish_draft, and unpublish, which restores that equality on
  # purpose). With no date: line typed, created_at is therefore written
  # from the very same Time object as date below. When the author *does*
  # type one, created_at keeps this pre-editor creation timestamp, the
  # two fields differ, and publish_draft leaves the typed date alone.
  # (Writing both from one object matters: this value is truncated to
  # minutes and taken before the editor opens, so comparing it against a
  # post-editor, seconds-precise date could never come out equal -- for a
  # long time every draft published as if hand-dated because of that.)
  suggested = Time.parse(Time.now.strftime('%Y-%m-%d %H:%M'))
  # Offered before the template is built, because restoring means opening
  # the editor on the recovered text INSTEAD of the template.
  restored = offer_editor_buffer('add')
  template = restored || build_frontmatter(title: '', tags: '', type: '') + "#{t('cli.template_body_placeholder')}\n"
  raw = edit_in_editor(template, FRONTMATTER_HINT, { 'kind' => 'add' })

  # Editor closed without saving (or saved untouched) leaves the template
  # byte-identical -- treat that as "nothing happened": no post, no toot,
  # no rebuild question. (This is how an accidental empty-template post once
  # made it all the way to a published Mastodon toot.)
  #
  # After a restore the comparison is against the RESTORED text, which is
  # the honest no-op test for that case: someone who recovers a draft and
  # closes the editor untouched has changed nothing this session either.
  if raw == template
    # Nothing is discarded here. An untouched editor wrote no buffer (see
    # edit_in_editor), so the only thing that could be deleted is text from
    # an EARLIER session -- recovered a moment ago, or left alone with [c].
    # Throwing that away would turn the action meant to protect it into the
    # one that loses it.
    # ⚠️ The FILE, not `restored`. restored is only non-nil after [r], so
    # somebody who chose [c] -- keep it, I am writing something else --
    # and then closed the editor untouched was told "nothing happened"
    # and nothing about their text. The [c] line said it stays, but that
    # scrolled past an editor session ago, and "the template was
    # unchanged, no post" is exactly the sentence that reads like
    # everything is gone. What the message claims is a fact on disk, so
    # the honest test is whether the file is there.
    warn t('cli.buffer_still_kept', path: EDITOR_BUFFER_PATH) if File.exist?(EDITOR_BUFFER_PATH)
    warn t('cli.template_unchanged')
    warn ''
    return
  end

  path = compose_post(raw, suggested, interactive: true)
  return if path.nil?

  final_slug = File.basename(path, '.json')
  unless rebuild_and_deploy(t('cli.generating_preview'))
    warn t('cli.draft_saved_preview_pending', slug: final_slug)
    warn ''
    return
  end

  draft_decision_loop(final_slug, path: path)
end

# After every draft change, it builds and deploys without asking -- the
# preview has to be on the live site, or it couldn't be opened from an iPad,
# which is the whole point.
# announce: false travels with the [p] choice, so `publish --no-announce`
# means the same thing whether the author looked at the preview first or
# not. Passed down rather than checked again inside publish_draft: the
# dialog is reachable from add, edit, unpublish and props as well, and
# none of those has been told to keep quiet.
def draft_decision_loop(slug, path: nil, announce: true)
  known_path = path
  if SITE_BASE_URL.to_s.empty?
    warn t('cli.base_url_missing_preview')
    warn ''
    return
  end

  loop do
    # The caller's own path when it still exists: `add` and `unpublish`
    # have the file in hand, and a second post sharing the slug in another
    # year would otherwise drop the author into the ambiguous-slug picker
    # -- over a post they did not choose and have not seen yet, which for
    # `add` ended the command with exit 1 instead of the draft dialog.
    path = known_path && File.exist?(known_path) ? known_path : find_post_path(slug)
    return unless path

    # The bytes are kept, not just the parsed post: this dialog then waits
    # on a keypress, and the scheduled-publish cron runs every 15 minutes.
    # [s] below hands them to prompt_and_schedule so write_scheduled_date
    # can refuse to write a capture the cron has already overtaken --
    # without them it would revert a published post to a draft and drop
    # the announcement URL. Every other scheduling path passes this; this
    # was the one that did not.
    raw = File.read(path, encoding: 'utf-8')
    post = JSON.parse(raw)
    return unless draft?(post)

    # No extra `puts` before "Preview:" -- rebuild_and_deploy (called right
    # before this, whether from cmd_add or the 'e' branch below) already
    # ended with a blank line after "Done:", so another one would double up.
    puts Tui.paint(t('cli.preview_label', url: draft_url(post)), :cyan)
    puts_local_preview_hint(draft_path(post))
    # No QR under a placeholder address: the code is there to carry the
    # draft to a phone, and a phone that scans example.com lands on a
    # domain this author does not own. A localhost code is no better --
    # it resolves to the phone itself.
    if Tui.interactive? && !placeholder_base_url? && (qr = QrCode.render(draft_url(post)))
      puts
      puts qr
      puts Tui.paint(t('cli.qr_hint'), :dim)
    end
    puts
    slot = next_publish_slot(path)
    langs = other_languages
    offer = translate_offer(langs)
    # A post already scheduled is asked about as one (#71): "keep as draft"
    # and "schedule (the next free slot)" read as if it were a plain draft,
    # while Enter leaves its date as it is and [s] moves it.
    scheduled_label = scheduled_label_of(post)
    prompt = if scheduled_label
               t('cli.what_next_prompt_scheduled', date: scheduled_label, translate: offer)
             elsif slot
               t('cli.what_next_prompt_slot', slot: slot.strftime(t('date_time_format')), translate: offer)
             else
               t('cli.what_next_prompt', translate: offer)
             end
    case Tui.key_choice(prompt)
    # Every action gets the path the dialog is SHOWING. Re-resolving by
    # slug here meant the screen could describe one post while the
    # keystroke acted on another -- two drafts sharing a slug in different
    # years is ordinary, and the dialog is where the author decides.
    when 'p' then return publish_draft(slug, path: path, announce: announce)
    when 'e' then edit_post(slug, path: path)
    when 's'
      puts
      # Scheduling hands the post to the cron, and the cron has never
      # heard of this run's flags: it decides silence from the post
      # itself (unlisted, already announced, backdated). So --no-announce
      # cannot travel with it, and saying nothing here would let the
      # author walk away believing it had.
      warn t('cli.no_announce_not_scheduled') unless announce
      # == true: :busy already said why nothing happened, and the dialog
      # coming back around is the retry.
      return if prompt_and_schedule(path, post, raw: raw) == true
    when 'd', ''
      puts
      say_where_the_draft_stands(slug, path, post, announce)
      puts
      return
    when 'x'
      next unless delete_post(slug, path: path)

      rebuild_and_deploy(t('cli.updating_preview'))
      return
    # #66: a site in more than one language offers the translation where
    # the draft was just written, rather than leaving the author to find
    # `./blog.sh translate` afterwards. Back here once it is saved, with
    # the draft still a draft and the question asked again.
    when 't'
      if langs.empty?
        puts t('cli.unknown_choice_pde')
      elsif (lang = langs.size == 1 ? langs.first : pick_translation_language(langs))
        puts
        cmd_translate(slug, lang, path: path)
      end
    else puts langs.empty? ? t('cli.unknown_choice_pde') : t('cli.unknown_choice_pdet')
    end
  end
end

# How a scheduled draft is named in the dialog: its date, and when that date
# is past, said to be -- "keep it scheduled for" a day gone by promised what
# had not happened, while the queue in the same run said nothing publishes it
# here (fleet over 1.11.1). nil for a draft that is not scheduled.
def scheduled_label_of(post)
  at = post['scheduled'] && (Time.parse(post['date'].to_s).getlocal rescue nil)
  return nil unless at

  date = at.strftime(t('date_time_format'))
  overdue = scheduler_ran? ? 'cli.queue_overdue' : 'cli.queue_overdue_no_scheduler'
  at <= Time.now ? "#{date} #{t(overdue)}" : date
end

# What [d] says on the way out of the dialog, from the post as it is NOW. The
# copy this dialog was drawn from was read before the keypress, and the
# scheduled-publish cron runs every fifteen minutes: "Still scheduled for ..."
# was said of a post the cron had published while the prompt waited (fleet
# over 1.11.1). A post that is no longer a draft is said to be published, one
# whose plan was moved says its new date.
#
# And --no-announce, which cannot travel with a plan (the cron decides
# silence from the post itself), is said not to have, here as [s] says it: a
# plan that is kept announces when its date comes.
def say_where_the_draft_stands(slug, path, shown, announce)
  fresh = begin
    where = File.exist?(path) ? path : find_post_path(slug, ask: false)
    where ? JSON.parse(File.read(where, encoding: 'utf-8')) : shown
  rescue JSON::ParserError, SystemCallError, SystemExit
    shown
  end
  unless draft?(fresh)
    puts t('cli.already_published', slug: slug, url: published_url(slug, post_time!(fresh).year, page: PostAddress.page?(fresh)))
    return
  end

  label = scheduled_label_of(fresh)
  if label
    puts t('cli.left_scheduled', date: label)
    warn t('cli.no_announce_not_scheduled') unless announce
  else
    puts t('cli.left_as_draft', slug: slug)
  end
end

# Asks for a publish date and schedules the draft under it. Shared by the
# [s] dialog choice and the standalone `schedule` command -- both ask the
# same question, and since the frontmatter no longer offers a date field,
# asking is the only way either of them can get one. Returns true when
# scheduled, false on cancel (an unreadable date re-asks in place rather
# than answering false -- both callers used to treat a typo differently,
# and only one of them by design), and :busy when a running publish holds
# the queue. No preview rebuild on the way out: the entered date shows on
# pages the publication regenerates anyway, and the middle of three builds
# on the road to "post tonight" was the one a beginner paid for nothing.
#
# No leading blank line here: the two callers arrive with different things
# above them. pick_from_list already ends with one, while the dialog's
# key_choice leaves the cursor right under the echoed keypress -- so that
# branch prints its own.
# Times already claimed by scheduled drafts, so the next offer skips
# them -- that is what turns a set of slots into a queue.
# except: the FILE of the post being scheduled, not its slug -- with the
# same slug in two years, a slug left the other post out of the queue.
def scheduled_entries(except: nil)
  skip = except && File.expand_path(except)
  PathGlob.under(CONTENT_DIR, '*', '*.json').filter_map do |file|
    next if skip && File.expand_path(file) == skip

    post = JSON.parse(File.read(file, encoding: 'utf-8')) rescue next
    next unless post.is_a?(Hash) && post['scheduled']

    time = Time.parse(post['date']) rescue next
    [time, post['slug']]
  end
end

# The configured? check comes FIRST and the archive is walked at most
# once: this runs on every redraw of the draft dialog, and on a
# 3000-post archive each pass costs a third of a second -- a site with no
# slots configured was paying it for nothing.
def next_publish_slot(path = nil, entries = nil)
  return nil unless PublishSlots.configured?

  PublishSlots.next_free(taken: (entries || scheduled_entries(except: path)).map(&:first))
end

# The occupied slots the offer had to walk past, in order, with the post
# sitting in each.
#
# Without this the offer states a result and hides its reasoning: a site
# with Saturday morning in its slots, whose Saturday is already taken, is
# offered Sunday evening and reads as a feature that skips Saturdays. That
# is the worst failure mode available -- correct behaviour that looks
# broken -- and it cost a real "scheduling seems broken" report against a
# queue that was working exactly as designed.
#
# Walks the calendar the same way next_free does (each step asks for the
# slot after the previous one), so the two can never disagree about what
# the slots are.
def slots_passed_over(slot, entries)
  return [] if slot.nil? || entries.nil? || entries.empty?

  by_minute = entries.each_with_object({}) { |(time, slug), acc| acc[time.to_i / 60] = slug }
  passed = []
  cursor = Time.now
  while (candidate = PublishSlots.next_free(taken: [], from: cursor)) && candidate < slot
    slug = by_minute[candidate.to_i / 60]
    passed << [candidate, slug] if slug
    cursor = candidate
  end
  passed
end

# Position in the queue, for the confirmation line: which scheduled post
# (if any) goes out immediately before this one.
def queue_position(time, entries)
  earlier = entries.select { |entry| entry.first <= time }.sort_by(&:first)
  return nil if earlier.empty?

  { count: earlier.size + 1, slug: earlier.last[1], date: earlier.last[0] }
end

def prompt_and_schedule(path, post, raw: nil)
  # Read once when slots are configured (the offer needs it); a site
  # without slots pays nothing here and reads the archive only after it
  # has actually scheduled something, for the queue line.
  entries = PublishSlots.configured? ? scheduled_entries(except: path) : nil
  slot = next_publish_slot(path, entries)
  if slot
    # The offer changes what an empty line means (it used to cancel), so
    # the prompt spells out both the accepting key and the cancel word
    # rather than letting the change happen silently.
    puts t('cli.schedule_slot_offer', slot: slot.strftime(t('date_time_format')))
    # Why this slot and not an earlier one. Said before the prompt, not in
    # the confirmation afterwards, because that is when the author is
    # deciding whether the offer looks right.
    passed = slots_passed_over(slot, entries)
    if passed.any?
      # One slot per line, like the queue block in the properties dialog:
      # joined into a sentence, two of them already ran past the width of a
      # terminal and read as prose to be skimmed rather than a list to be
      # checked against.
      puts t('cli.schedule_slots_taken')
      passed.each { |time, slug| puts "     #{time.strftime(t('date_time_format'))} → '#{slug}'" }
      # The road to an EARLIER slot, said exactly where the author is
      # looking at a full queue and an offer a month out. The two-step is
      # by design (the queue owns the ordering), but a design nobody
      # mentions at this prompt reads as "the queue is full, tough luck".
      puts Tui.paint("   #{t('cli.schedule_queue_hint')}", :dim)
      puts
    end
  end
  # NOT `raw = ...`: this method's raw: keyword is the file's bytes as
  # they looked before the dialog opened -- the staleness guard's whole
  # evidence. Reusing the name here once overwrote that capture with the
  # typed date line, and the guard then compared the post file against
  # the answer "2026-12-24 08:00", failed by construction, and every
  # scheduling path in the CLI aborted with "changed on disk".
  # A loop, not one attempt: a typo in the date used to END the standalone
  # command (exit 0, post untouched) while the draft dialog's [s] asked
  # again -- but only because its menu happens to loop. Two behaviours for
  # the same question; now the question itself re-asks until it gets a
  # date, a cancel, or the end of input.
  date = nil
  loop do
    if slot
      # The time on the key itself (#74): the line above it ends on carrying
      # the post to the front of the queue, and "[Enter] accept" read as
      # accepting THAT, when it takes the slot offered.
      puts t('cli.schedule_slot_keys', slot: slot.strftime(t('date_time_format')), cancel_word: t('cli.cancel_word'))
      print '> '
    else
      print t('cli.schedule_date_prompt')
    end
    answer = $stdin.gets
    # EOF is not Enter. With an offer on screen an empty line accepts, and
    # Ctrl-D (or a piped run whose input ran out) would otherwise schedule
    # and announce a post nobody confirmed -- and inside a loop it would
    # re-ask forever.
    return false if answer.nil?

    input = answer.strip
    return false if input.empty? && slot.nil?
    return false if input.downcase == t('cli.cancel_word')
    # Esc backs out here too. The line is read cooked, so the key arrives as
    # a character: it piled up as ^[ and the only ways out were the cancel
    # word and Ctrl+C, on the one question that decides when a post goes
    # out and gets announced.
    return false if input.include?("\e")

    date = if input.empty?
             slot
           else
             begin
               Time.parse(input)
             rescue ArgumentError
               nil
             end
           end
    if date.nil?
      puts t('cli.schedule_date_invalid')
      next
    end
    if date <= Time.now
      puts t('cli.schedule_date_not_future')
      # An offer can expire mid-dialog: the slot is computed before the
      # loop, and a long hesitation (or a slot minutes away) leaves
      # [Enter] advertising a time this guard now refuses -- every press
      # of it, forever. Recomputed from the same entries: their times
      # only aged, and a queue changed underneath is caught at the write.
      if input.empty? && slot
        slot = next_publish_slot(path, entries)
        puts t('cli.schedule_slot_offer', slot: slot.strftime(t('date_time_format'))) if slot
      end
      date = nil
      next
    end

    break
  end

  # :busy, distinct from false: false means the author declined or the
  # input did not parse, and the standalone command answers that with
  # exit 0. A publish holding the lock is neither -- the caller whose
  # exit code somebody scripts against answers it with BUSY_EXIT, like
  # cmd_rebuild has since the lock existed.
  new_path = write_scheduled_date(path, post, date, raw: raw)
  return :busy if new_path.nil?

  # No preview rebuild here any more: scheduling a post written this
  # session used to build and deploy the site a SECOND time only to
  # stamp a new date on a draft preview the publication throws away --
  # the add-time build already shows the content, and the cron's build
  # ships the real page. The queue screen never rebuilt here either.
  puts Tui.paint(t('cli.scheduled_label', slug: post['slug'], date: date.strftime(t('date_time_format'))), :green)
  position = queue_position(date, entries || scheduled_entries(except: new_path))
  if position
    puts t('cli.schedule_queue_position', count: position[:count], slug: position[:slug],
                                          date: position[:date].strftime(t('date_time_format')))
  end
  puts t('cli.schedule_cron_note')
  puts
  true
end

def announce_on_publish(post, year, date, ask: true, defer: false)
  # Before everything else, the record on the post itself: an announcement
  # that already exists is never repeated from here -- not by publish, not
  # by the standalone toot/bluesky commands, which all arrive through this
  # method. A second one does not replace the first, it strands the
  # replies under it; unpublish keeps the address on the post for exactly
  # this check to find (its own message promises that publishing again
  # will not add a second one -- this is where that promise is kept, and
  # it used not to be kept anywhere). Wanting a fresh announcement anyway
  # is expressed by deleting the address fields from the post's JSON: an
  # edit deliberate enough to mean it.
  if Publishing.announced?(post)
    warn t('cli.announcement_exists', url: Publishing.announcement_url(post))
    return nil
  end

  # Before the question, not after it: with no network there is nothing the
  # answer could change, and being asked to confirm an announcement that
  # cannot happen -- then being told it did not happen -- is two screens of
  # ceremony over one missing section. announce_post keeps the same guard
  # for any future caller that does not come through here.
  if SiteConfig.comment_network.nil?
    warn t('cli.no_network_toot')
    return nil
  end

  force = false
  unless Publishing.within_recency_window?(date)
    # `--yes` answers the questions it can answer; this one it declines.
    # The question is "this post is old -- announce it anyway?", and a run
    # with nobody watching must not answer yes to that on its own: the
    # post still publishes, and the one step that cannot be taken back
    # goes unmade. Backdating an import is exactly this case.
    unless ask
      warn t('cli.toot_skipped_old', date: date.strftime(t('date_format')))
      return nil
    end

    answer = Tui.key_choice(t('cli.date_outside_window_prompt', date: date.strftime(t('date_format'))))
    # Saying no here is a decision, and it used to be reported as a
    # failure: the question scrolled away, "Failed to send the toot (see
    # above)" took its place, and above it was the question the author had
    # just answered. It says what happened instead.
    unless Tui.yes?(answer)
      warn t('cli.toot_declined')
      return nil
    end

    force = true
  end

  announce_post(post, year: year, date: date, force: force, defer: defer)
end

# `path:` names the exact post when the caller already has it. The queue
# holds one row per scheduled post, and two of them can share a slug in
# different years -- looking the post up by slug again would publish, and
# ANNOUNCE, whichever the lookup preferred rather than the row the author
# picked.
def publish_draft(slug, path: nil, announce: true, asked: true)
  path ||= find_post_path(slug)
  abort t('cli.post_not_found', slug: slug) unless path

  post = JSON.parse(File.read(path, encoding: 'utf-8'))
  unless draft?(post)
    puts t('cli.already_published', slug: slug, url: published_url(slug, post_time!(post).year, page: PostAddress.page?(post)))
    puts
    return
  end

  # 🪤 The languages question, where the wizard asks it. `./blog.sh publish`
  # refuses a post the site cannot show in every language it publishes and
  # names `--allow-partial`; this path asked NOTHING, so the same decision
  # was enforced on the command line and skipped one screen into the
  # wizard. It is a question here rather than that refusal, because a flag
  # is not something anybody can type at a keypress prompt.
  return unless asked ? offer_missing_languages(slug, post) : true

  # If the date is still whatever the template suggested at creation time,
  # the author never touched it, so it publishes with the current time.
  # If they overwrote it, that's a deliberate decision left alone -- so
  # publishing into the past works too.
  #
  # A date in the FUTURE is neither, and never a hand-picked publication
  # date: `schedule` is the only thing that sets one, as an instruction to
  # the cron. Publishing by hand overtakes that plan, so it means now --
  # otherwise the post lands on the site dated days ahead, and the CLI
  # calls it "backdated" while doing it. Covers both the still-scheduled
  # draft and one whose schedule was just cancelled with [n], which keeps
  # the date the schedule gave it.
  future = post_time!(post) > Time.now
  untouched = future || (post['created_at'] && post['date'] == post['created_at'])
  date = untouched ? Time.now : post_time!(post)
  puts(untouched ? t('cli.publish_date_now', date: date.strftime(t('date_time_format')))
                 : t('cli.publish_date_kept', date: date.strftime(t('date_time_format'))))

  new_year = date.year.to_s
  # Written BEFORE anything is published, the way scripts/publish_scheduled.rb
  # has done it since 1.3 and for the same reason. This path used to write it
  # only if the build or the deploy RETURNED a failure -- so a signal, an OOM
  # kill or a closed SSH session during the build, which is minutes on a large
  # archive, left the post published on disk, the toot live and unrecallable,
  # the page never uploaded, and nothing anywhere recording the debt. The next
  # tick found nothing due, no marker, and exited 0 in silence. The marker
  # means "the site owes a deploy", which is true from the moment there is
  # something to publish -- not from the moment something goes wrong.
  Publishing.mark_deploy_pending
  new_path, updated = Publishing.publish(path, post, date: date)

  # announce: false is `--no-announce` -- publish the page, say nothing
  # anywhere. Not the same as an announcement that failed: nothing is
  # attempted, so nothing is recorded on the post either, and announcing
  # it later by hand with `toot` still works.
  #
  # ⚠️ asked, not Tui.interactive?. Deciding this from the TERMINAL was
  # wrong in both directions at once. Under `--yes` on a tty -- which is
  # every ssh -t, every tmux, every person typing it -- the backdating
  # question was asked after all, and the run then sat on a keypress
  # forever with the post ALREADY published on disk, the deploy owed and
  # nothing built. And down a pipe without `--yes` it stopped asking a
  # question it had always asked, so a piped run that used to answer yes
  # and announce quietly stopped announcing. Only the flag knows whether
  # anybody is there to answer.
  #
  # A site with no network publishes without a word about it: that is a
  # site that announces nowhere by choice, not a broken config, and the
  # "check your section header" advice under every publish said otherwise
  # (second trial, 25. 9. 2026). An explicit toot or bluesky still says it.
  announce &&= !SiteConfig.comment_network.nil?
  # Asked and checked now, while the person is here; SENT once the page is
  # live, so the address in the toot never leads to a page that is not there
  # yet (Publishing::ANNOUNCE_PENDING). What this holds is the sending.
  send_announcement = announce ? announce_on_publish(updated, new_year, date, ask: asked, defer: true) : nil
  # A site that goes nowhere is not announced: its page is built here and is
  # on no server, so the toot would point at nothing (fleet over 1.12, 03/5;
  # so since 1.0). Said, with the command for when it is online.
  if send_announcement && !deploys_somewhere?
    send_announcement = nil
    command = SiteConfig.comment_network == :bluesky ? 'bluesky' : 'toot'
    warn t('cli.announce_goes_nowhere', slug: slug, command: command)
  end
  # Owed BEFORE the build, for the same reason the deploy marker above is:
  # a run stopped during the build or the deploy (Ctrl-C, a closed SSH
  # session, a kill) must leave the debt behind for the cron to pay once the
  # page is out. Written only after a failed deploy, it was lost with the
  # run, and the post stayed unannounced with nothing saying so.
  # --no-announce is a decision about this publication: a debt left by an
  # earlier one (a deploy that failed, then unpublish) is dropped with it.
  if send_announcement
    Publishing.owe_announcement(new_path)
  else
    Publishing.settle_announcement(path)
    Publishing.settle_announcement(new_path)
  end

  puts t('cli.published_label', path: new_path)
  # The path is the answer, deployed or not: add <file> reads back the
  # post from it. Re-resolving the slug afterwards asked which year --
  # on a terminal it waited for an answer, with the post already
  # published and announced -- and under --json it wrote the question
  # where the answer should have been.
  unless rebuild_and_deploy(t('cli.publishing'))
    # Not announced: the page is not there. The debt is written down, and
    # the next tick of the publishing cron that gets a deploy through sends it.
    if send_announcement
      command = SiteConfig.comment_network == :bluesky ? 'bluesky' : 'toot'
      warn t('cli.announce_waits_for_deploy', slug: slug, command: command)
    end
    return new_path
  end
  # No extra `puts` before "Done:" -- rebuild_and_deploy ended with a blank
  # line after its own "Done: uploaded...", same doubling as
  # draft_decision_loop above.
  puts Tui.paint(t('cli.done_label', url: published_url(slug, new_year, page: PostAddress.page?(updated))), :green)
  puts_local_preview_hint(published_path(slug, new_year, page: PostAddress.page?(updated)))
  puts t('cli.backdated_note') unless untouched
  puts
  announce_after_deploy(send_announcement, new_path, updated)
  new_path
end

# The announcement, now that the page is live: sent, written onto the post,
# and put on the page by a second build -- the page draws its comment thread
# from the toot's address. That build is quick (the cache holds all but this
# one post); if it fails the site is marked as owing a deploy, as for any
# other, and the toot is already right: its link works.
#
# Claimed first: if the cron already paid this debt while the deploy ran,
# the toot is out and a second one would stand beside it. Written onto the
# post as it is now on disk, not the copy read before the build.
#
# A post no longer at its path was deleted or renamed while the deploy ran:
# deleted, it is not announced; renamed, its debt went with it and the next
# run pays it at the new address (second fleet over 1.12, 02/3).
def announce_after_deploy(sending, path, post)
  return unless sending
  unless File.exist?(path)
    Publishing.settle_announcement(path)
    return
  end
  return unless Publishing.claim_announcement(path)

  fields = sending.call
  return unless fields

  post.replace(Publishing.record_announcement(path, fields, post))
  rebuild_and_deploy(t('cli.adding_comments'))
end

# The answer sticks for the rest of the run. publish/edit/delete resolve
# the slug again at every internal step (draft_decision_loop, publish_draft,
# delete_post each take a slug, not a path), so one command asked the same
# "which year?" question two or three times -- and answering differently
# silently retargeted it mid-flow, up to and including trashing the post
# the author had not picked. Re-resolved automatically when the chosen file
# moves (a year-changing edit) or goes away (a delete), so a stale answer
# can't outlive its post.
RESOLVED_PATHS = {}

# A post may be named as year/slug ("2026/pilot"), which is how a program
# says which one it means where two years share a slug. The name is taken
# apart once, where it comes in: everything after that goes on working with
# the bare slug, and the year only narrows the lookup.
NAMED_YEARS = {}

def take_slug(word)
  parts = word.to_s.scrub.match(%r{\A(\d{4})/([^/]+)\z})
  return word unless parts

  NAMED_YEARS[parts[2]] = parts[1]
  parts[2]
end

# The files of the year the caller named -- all of them when none was. A
# post this run has moved to another year is looked for where it went.
def in_named_year(slug, files)
  return files unless NAMED_YEARS[slug]

  year = Publishing.moved_to(slug) || NAMED_YEARS[slug]
  files.select { |file| File.basename(File.dirname(file)) == year }
end

# Every year that has a post file under this slug.
def years_holding(slug)
  PathGlob.under(CONTENT_DIR, '*', "#{PathGlob.literal(slug)}.json")
          .select { |found| PathGlob.named?(found, "#{slug}.json") }
          .map { |found| File.basename(File.dirname(found)) }.sort
end

# sentence: what is said when nobody can be asked. The one about --yes and
# publishing through `props` was said by every command that looks a post
# up for a program -- so an app opening a post to read it was told to
# publish it (fleet, 8. 10. 2026). Publishing keeps that sentence; the
# rest say what happened.
def find_post_path(slug, ask: true, sentence: 'cli.slug_ambiguous')
  chosen = RESOLVED_PATHS[slug]
  return chosen if chosen && File.exist?(chosen)

  # The post picked earlier in this run and since moved to another year
  # (a schedule or date change in `props`) is followed there, not asked
  # about again.
  if chosen && (moved = Publishing.moved_to(slug))
    there = File.join(CONTENT_DIR, moved, "#{slug}.json")
    return RESOLVED_PATHS[slug] = there if File.exist?(there)
  end

  # The slug is a name, not a pattern -- see PathGlob.literal. Without it
  # every command that resolves a post by slug ("foto[1]", which a hand
  # edit or an import can mint) answered "post not found" over a post the
  # build was publishing.
  # ...and a name to the letter, whatever the volume makes of letters
  # (PathGlob.named?).
  matches = PathGlob.under(CONTENT_DIR, '*', "#{PathGlob.literal(slug)}.json").select { |found| PathGlob.named?(found, "#{slug}.json") }.sort
  matches = in_named_year(slug, matches)
  return matches.first if matches.size <= 1

  # A caller that cannot be asked is told which years exist and stopped.
  # Guessing the oldest is what this method used to do for everybody, and
  # it acted on posts nobody had chosen.
  unless ask
    # refuse, not abort: under --json this is an answer like any other,
    # and an abort here escaped the whole contract -- prose on a stderr
    # the phone throws away, and a status of 1 where the caller was
    # promised an object and a zero. Without --json refuse IS abort.
    years = matches.map { |m| File.basename(File.dirname(m)) }
    refuse('ambiguous_slug', t(sentence, slug: slug, years: years.join(', ')), 'years' => years)
  end

  RESOLVED_PATHS[slug] = pick_among_years(slug, matches)
end

# The same slug can legitimately live in several years (backdating makes
# that easy), and glob order used to decide which post edit/delete/toot
# acted on -- always the oldest, silently. Never guess between them: show
# every match and make the author choose. A number picks that post;
# anything else cancels, same contract as the other pickers.
def pick_among_years(slug, paths)
  # An unreadable file is dropped rather than shown: post_summary has
  # already named it, and a row and its path must stay index-aligned.
  readable = paths.filter_map { |f| (summary = post_summary(f)) && [f, summary] }
  abort t('cli.post_not_found', slug: slug) if readable.empty?

  # If only one copy could be read, there is nothing to choose between --
  # the "ambiguity" is with a file nothing can read, which post_summary has
  # already reported. Use the readable one rather than asking "which of the
  # 1?" and calling it years.
  if readable.size == 1 && paths.size > 1
    warn t('cli.ambiguous_one_readable', slug: slug)
    return readable.first.first
  end

  paths = readable.map(&:first)
  rows = readable.map { |(_, summary)| summary_row(summary) }
  question = t('cli.ambiguous_slug', slug: slug, count: paths.size)

  if Tui.interactive?
    # The question goes INTO the frame. Printed above it, as it used to be,
    # the frame would paint straight over it.
    choice = Tui.menu(rows, header: [question, ''],
                            hint: t('cli.menu_hint_plain', count: [rows.size, 9].min))
    cancel_pick! if choice.nil?
    puts
    return paths[choice]
  end

  puts question

  rows.each_with_index { |row, i| puts "#{i + 1}) #{row}" }
  puts
  print t('cli.enter_number')
  input = $stdin.gets&.strip.to_s
  puts
  # "".to_i and "abc".to_i are both 0 and [-1] is the LAST element -- only
  # a plain in-range number counts, anything else cancels (see the import
  # menu incident this comment style comes from).
  abort t('cli.cancelled_empty') unless input =~ /\A\d+\z/ && (1..paths.size).cover?(input.to_i)
  paths[input.to_i - 1]
end

# A standalone (re-)send of the comment toot -- works for any published
# slug, not just at the moment of publish. Typically for imported posts
# without a toot, or when the original one was lost/deleted. Rejects a
# draft, since the toot carries published_url and would point at a
# nonexistent page before publishing. An existing mastodon_url is never
# overwritten -- there's no reason for a second toot on the same post (see
# unpublish, where the old one can be deleted).
def cmd_toot(slug)
  if SiteConfig.comment_network == :bluesky
    puts t('cli.use_bluesky_command')
    puts
    return
  end

  path = find_post_path(slug)
  abort t('cli.post_not_found', slug: slug) unless path

  post = JSON.parse(File.read(path, encoding: 'utf-8'))
  if draft?(post)
    warn t('cli.still_draft_toot', slug: slug)
    warn ''
    return
  end

  # No own already-announced check: announce_on_publish below carries it,
  # for every caller alike -- and unlike the truthy test that used to sit
  # here, it is not fooled by an empty string into refusing a first toot,
  # and not blind to an announcement living on the other network.
  # The year of the ADDRESS, not of the folder. A post whose date was
  # corrected across a year keeps its file where it was -- the engine says
  # so in half a dozen comments -- and the announcement is public and
  # cannot be edited afterwards, so getting it from the folder meant a
  # permanent link into nothing.
  date = post_time!(post)
  year = PostAddress.date_year(post)
  fields = announce_on_publish(post, year, date)
  # false means the network was asked and said no -- the poster has already
  # printed what it heard, so "see above" has an above. nil means nobody
  # was asked, and whichever guard declined to ask said why: unlisted, no
  # base URL, no network configured, a date outside the window the author
  # then refused. Printing "Failed" over those is a second, wrong answer to
  # a question already answered -- and over the silent ones it was the only
  # answer, pointing at nothing.
  if fields == false
    warn t('cli.toot_failed')
    warn ''
    return
  elsif fields.nil?
    warn ''
    return
  end

  AtomicWrite.write_json(path, post.merge(fields))
  # A toot a failed deploy left owed (Publishing::ANNOUNCE_PENDING) is paid.
  Publishing.settle_announcement(path)
  puts t('cli.tooted', url: fields['mastodon_url'])
  puts
end

# The Bluesky counterpart of cmd_toot: a standalone (re-)send of the
# announcement, for sites whose comment network is Bluesky. Same rules --
# published posts only, an existing announcement is never overwritten.
def cmd_bluesky(slug)
  unless SiteConfig.comment_network == :bluesky
    puts t('cli.use_toot_command')
    puts
    return
  end

  path = find_post_path(slug)
  abort t('cli.post_not_found', slug: slug) unless path

  post = JSON.parse(File.read(path, encoding: 'utf-8'))
  if draft?(post)
    warn t('cli.still_draft_toot', slug: slug)
    warn ''
    return
  end

  # announced?, not a bare bluesky_url test: a post whose announcement
  # lives on Mastodon must refuse here too (a second thread on a second
  # network strands the first all the same), and the recovery lookup
  # below is for posts with NO announcement on record -- running it over
  # one that has an address would be a network call asking a question the
  # post already answers.
  if Publishing.announced?(post)
    puts t('cli.announcement_exists', url: Publishing.announcement_url(post))
    puts
    return
  end

  # The address year again, not the folder's: what goes out in a toot is
  # public and cannot be corrected afterwards.
  date = post_time!(post)
  year = PostAddress.date_year(post)

  # Before sending: is one already out there? This command runs precisely
  # when the post carries no announcement address -- which means either
  # none was ever sent, or one was sent and the reply never came back. The
  # second case used to end with two announcements of the same post.
  # The address the announcement carries is the one it is found by later,
  # so this has to ask the same question the announcement asked.
  # BOTH shapes for a page: until 1.4 an announcement carried
  # /posts/<year>/<slug>/ even for a page, so looking only for the address
  # a page has today would miss the announcement that is actually out
  # there -- and the post would be announced a second time.
  candidates = [Publishing.post_url(post['slug'], year, page: PostAddress.page?(post))]
  candidates << Publishing.post_url(post['slug'], year, page: false) if PostAddress.page?(post)
  if (found = candidates.uniq.filter_map { |url| BlueskyPoster.find_announcement(url) }.first)
    updated = post.merge('bluesky_url' => found[:url], 'bluesky_uri' => found[:uri])
    AtomicWrite.write_json(path, updated)
    puts t('cli.bluesky_recovered', url: found[:url])
    puts
    return
  end

  fields = announce_on_publish(post, year, date)
  # Same contract as `toot` above: false was refused by the network, nil was
  # never attempted and said why.
  if fields == false
    warn t('cli.bluesky_failed')
    warn ''
    return
  elsif fields.nil?
    warn ''
    return
  end

  AtomicWrite.write_json(path, post.merge(fields))
  Publishing.settle_announcement(path)
  puts t('cli.bluesky_posted', url: fields['bluesky_url'])
  puts
end

# `publish` no longer publishes directly -- it opens the same preview/decision
# loop as `add`/`edit`, so before a draft is actually sent out, it can still
# be looked at one more time or sent back to editing. The actual publishing
# only happens via the [p] choice in draft_decision_loop, which calls publish_draft.
# `publish <slug> --yes --json`: publishing with the answer as one object,
# for the same callers `add --json` exists for -- a shortcut on a phone, a
# cron job, a script. The phone is the reason it had to exist at all: a
# post written there arrives as a draft, and until now the only way to put
# it out was a terminal.
#
# --json without --yes is refused rather than assumed: without it the
# draft dialog would be waiting for a keypress that a program is never
# going to send, and a promise that the whole output is one object cannot
# be kept by a run that stops to ask something.
def cmd_publish(slug, yes: false, announce: true, json: false, allow_partial: false, compact: false)
  JSON_REFUSALS[:enabled] = json
  return publish_as_json(slug, announce: announce, allow_partial: allow_partial, compact: compact) if json

  publish_interactively(slug, yes: yes, announce: announce, allow_partial: allow_partial)
end

# The whole run under one refusal contract: anything that would have been
# an abort with prose on stderr becomes an object with a code, and the
# status stays 0 because the object IS the answer. iOS Shortcuts throws
# away the output of a command that failed, which is the same reason
# `add --json` leaves with zero.
# --compact: the post was scheduled, and the posts behind it in the queue
# step forward into its slot -- the question the queue screen asks after
# [p], answered in advance.
def publish_as_json(slug, announce: true, allow_partial: false, compact: false)
  as_the_one_writer('publish') { publish_and_answer(slug, announce: announce, allow_partial: allow_partial, compact: compact) }
rescue Refused => e
  puts JSON.generate({ 'ok' => false, 'error' => e.code, 'message' => e.message }.merge(e.data))
  exit 0
end

def publish_and_answer(slug, announce:, allow_partial:, compact:)
  path = find_post_path(slug, ask: false, sentence: 'cli.publish_yes_ambiguous')
  refuse('not_found', t('cli.post_not_found', slug: slug)) unless path

  post = JSON.parse(File.read(path, encoding: 'utf-8'))
  unless draft?(post)
    # Not a failure of the machine and not a success of the request: the
    # post is out, and the caller asked for something that has already
    # happened. Named so a phone can say so in its own words.
    refuse('already_published',
           t('cli.already_published', slug: slug,
                                      url: published_url(slug, post_time!(post).year,
                                                         page: PostAddress.page?(post))))
  end
  refuse_partial!(post, slug, allow_partial, json: true)

  rest = []
  freed = nil
  if compact && post['scheduled']
    entries = queue_entries
    index = entries.index { |e| File.expand_path(e[:path]) == File.expand_path(path) }
    rest = index ? entries[(index + 1)..] : []
    freed = post_time!(post)
  end
  moved, warnings = begin
    quietly(true) { publish_draft(slug, path: path, announce: announce, asked: false) }
  rescue SystemExit => e
    refuse('publish_refused', e.message.to_s)
  end
  compacted = 0
  if freed
    compacted, more = quietly(true, keep_stdout: true) { compact_queue(freed, rest) }
    # `compacted` says how many moved; the screen's sentence about it is
    # not a warning (without_own_report).
    warnings += without_own_report(more, 'cli.queue_compacted')
  end
  puts JSON.pretty_generate(post_answer(moved || path, warnings).merge('compacted' => compacted))
end

def publish_interactively(slug, yes: false, announce: true, allow_partial: false)
  # ask: false is --yes. find_post_path ASKS when a slug lives in more
  # than one year -- backdating makes that ordinary, and the picker is a
  # full-screen menu -- and under --yes there is nobody to work it: on a
  # tty the run stopped there for good, off one it took the first row by
  # itself and published a post the caller had not named. Asked here
  # rather than pre-checked with a second glob of my own: where a post
  # lives is one question and belongs in one method.
  path = find_post_path(slug, ask: !yes)
  abort t('cli.post_not_found', slug: slug) unless path

  post = JSON.parse(File.read(path, encoding: 'utf-8'))
  unless draft?(post)
    puts t('cli.already_published', slug: slug, url: published_url(slug, post_time!(post).year, page: PostAddress.page?(post)))
    puts
    return
  end
  refuse_partial!(post, slug, allow_partial)

  # The one path into the draft dialog that never built: add, edit and
  # unpublish all rebuild before it, so the Preview line the dialog prints
  # points at a page that exists. A draft that arrived by import or by a
  # hand-written JSON had a dead preview here -- and since scheduling
  # stopped rebuilding, nothing later covered for it. Built only when the
  # page is actually missing: a build is the expensive step on a large
  # archive, and the ordinary publish-after-edit walk has already paid it.
  # A draft without a token has no preview address to be dead; the build
  # would not conjure one.
  # ...but not under --yes, which never shows the dialog this preview is
  # for. On a large archive that is minutes of building a page nobody
  # will open, immediately before publishing throws it away again.
  token = post['draft_token'].to_s
  unless yes || token.empty? ||
         File.exist?(File.join(ROOT, 'public.nosync', 'draft', token, slug, 'index.html'))
    rebuild_and_deploy(t('cli.generating_preview'))
  end

  # `--yes` is the whole of the draft dialog answered in advance with [p].
  # It skips the preview, the QR code and the question -- everything that
  # exists to give a person a look before they commit -- and goes straight
  # to publishing, which is what a shortcut or a script is asking for when
  # it passes the flag.
  return publish_draft(slug, path: path, announce: announce, asked: false) if yes

  draft_decision_loop(slug, path: path, announce: announce)
end

# Marks a draft for automatic publishing by cron
# (scripts/publish-scheduled.sh) once its date arrives -- or cancels the
# mark when run on an already scheduled post (a toggle). Asks for the
# date, exactly as the [s] dialog choice does: it used to require one set
# to the future via `edit` beforehand, which stopped being a usable route
# when the frontmatter template dropped its date field.
def cmd_schedule(slug, allow_partial: false)
  path = find_post_path(slug)
  abort t('cli.post_not_found', slug: slug) unless path

  raw = File.read(path, encoding: 'utf-8')
  post = JSON.parse(raw)
  # Asked here as well as at publish: scheduling IS publishing, only later
  # and with nobody watching when it happens.
  unless draft?(post)
    puts t('cli.schedule_only_drafts', slug: slug)
    puts
    return
  end
  # After the draft question, not before it: a published post is not
  # missing a translation, it is simply not something you schedule.
  refuse_partial!(post, slug, allow_partial) unless post['scheduled']

  if post['scheduled']
    # The same exit code cmd_rebuild answers a held lock with: somebody
    # scripting `blog.sh schedule` must not read "a publish was in the
    # way" as "unscheduled". In the wizard the SystemExit is caught like
    # every other cmd_* abort.
    exit RunLock::BUSY_EXIT unless unschedule_post(path, post, slug, raw: raw)
    return
  end

  # The bytes from before the prompt ride along, so the cron publishing
  # this exact post mid-dialog is caught -- the same guard every other
  # path into scheduling already carries.
  exit RunLock::BUSY_EXIT if prompt_and_schedule(path, post, raw: raw) == :busy
end

# Shared by the CLI toggle above and the [n] action in the properties
# dialog -- the wizard lost the standalone `schedule` menu item, so
# without this the dialog could plan a post but never change its mind.
# `raw:` for the same reason write_scheduled_date takes it: this writes a
# captured post back after a prompt, and the cron may have published it in
# the meantime.
def unschedule_post(path, post, slug, raw: nil)
  # Same lock as write_scheduled_date above, same reason: the capture this
  # writes back must not overwrite what a mid-dialog tick just published.
  held = RunLock.hold(ROOT, label: 'queue') do
    abort_if_post_changed(path, raw, slug) if raw
    updated = post.dup
    updated.delete('scheduled')
    # Back to the date the plan overwrote. created_at would be the wrong
    # answer for a draft that was backdated on purpose: its date is not
    # its created_at, and that date is exactly what it must get back.
    back = updated.delete('date_before_schedule')
    updated['date'] = back if back
    when_to_file = begin
      Time.parse(updated['date'].to_s)
    rescue StandardError
      nil
    end
    if when_to_file
      write_in_year_of(path, updated, when_to_file, slug: slug)
    else
      AtomicWrite.write_json(path, updated)
    end
  end
  # false, not a bare return: the queue screen decides whether to offer
  # compacting the slots behind this post by this answer, and a decline
  # that returned the same nil as success once shifted the queue onto a
  # slot the refused unschedule never freed -- two posts on one time,
  # published (and announced) by a single tick.
  if held == RunLock::BUSY
    warn t('cli.queue_busy')
    warn ''
    return false
  end

  puts t('cli.unscheduled_label', slug: slug)
  puts
  true
end

# Writes `date` into a draft as its scheduled publish time. A date in
# another year moves the post, JSON and media together. Left in the old
# year's folder the two disagree: the build derives both the URL and the
# media lookup from the date, so the draft preview loses every image --
# and publishing it later hits the same missing media year that used to
# abort the cron. Shared by prompt_and_schedule and the queue screen,
# which rewrites times too. Returns the (possibly moved) path.
#
# `raw:` is the bytes the caller read before it started asking questions.
# Every caller here writes a captured copy of the post back, and the
# scheduled-publish cron runs every 15 minutes -- so between that read and
# this write the post may already be published, announced and live. Writing
# the capture then reverts it to a draft, drops the announcement URL (so
# `unpublish` could never delete the toot), lets the next deploy --prune
# take the live page down, and lets the next cron tick publish and announce
# it a second time. The check therefore belongs HERE, at the last
# instruction before the write, not at the top of a dialog that then waits
# for a keypress.
# The byte compare above is only half the guard: the compare and the write
# have to sit under the same lock the cron takes, or a tick landing between
# them writes the capture back over a post the tick just published -- the
# queue screen has held it since the lock existed, and this is the [s]
# dialog's and the standalone schedule's turn. Reentrant under
# apply_queue_moves (RunLock.hold yields straight through for a holder), so
# the queue screen pays nothing for it. Returns nil without writing when a
# publish is running; callers treat that like any other declined prompt.
# A post's folder IS its year, so a write that changes the date can move
# the file -- and the media with it, because the build derives both the
# address and the media lookup from the date. Scheduling always knew this;
# cancelling a plan did not, and left the post in the year of a slot it no
# longer had. One function, so the two cannot drift apart again.
def write_in_year_of(path, updated, date, slug:)
  new_year = date.year.to_s
  new_path = File.join(CONTENT_DIR, new_year, "#{slug}.json")
  # Asked whether or not the file moves: a date that stays inside the
  # year can still land the post on an address another post is served
  # at, and the old guard only looked when the folder changed.
  taken = AddressGuard.occupant(updated, content_dir: CONTENT_DIR,
                                slug: slug, except: path, path: new_path)
  abort t('cli.post_already_exists', slug: slug, path: taken) if taken

  if File.expand_path(new_path) != File.expand_path(path)
    FileUtils.mkdir_p(File.dirname(new_path))
    Publishing.relocate_media(slug, File.basename(File.dirname(path)), new_year)
    AtomicWrite.write_json(new_path, updated)
    File.delete(path)
    Publishing.move_announcement(path, new_path)
  else
    AtomicWrite.write_json(new_path, updated)
  end
  new_path
end

def write_scheduled_date(path, post, date, raw: nil, slug: nil)
  held = RunLock.hold(ROOT, label: 'queue') do
    abort_if_post_changed(path, raw, slug || post['slug']) if raw
    updated = post.merge('date' => date.iso8601, 'scheduled' => true)
    # The date the slot is about to overwrite, kept so cancelling the plan
    # can give it back. Only on the way IN: rescheduling an already planned
    # post would otherwise remember a slot instead of the post's own date.
    # A post scheduled by an older version has none, and cancelling leaves
    # it as it always did -- there is nothing to put back.
    updated['date_before_schedule'] = post['date'] unless post['scheduled']
    write_in_year_of(path, updated, date, slug: post['slug'])
  end
  if held == RunLock::BUSY
    warn t('cli.queue_busy')
    return nil
  end

  held
end

# --- the queue screen -------------------------------------------------

# Every scheduled draft in publish order, with everything an action needs
# in hand. Re-collected before every redraw on purpose: the scheduled-
# publish cron runs every 15 minutes, and a post it published mid-session
# must drop out of the list rather than get swapped around as a stale
# copy.
def queue_entries
  PathGlob.under(CONTENT_DIR, '*', '*.json').filter_map do |file|
    raw = File.read(file, encoding: 'utf-8') rescue next
    post = JSON.parse(raw) rescue next
    next unless post.is_a?(Hash) && post['scheduled']

    time = Time.parse(post['date']) rescue next
    # The bytes travel with the entry, not just the parsed hash: every
    # write below happens after a prompt that can sit open for minutes,
    # and this is what the staleness guard compares against at the last
    # possible moment (see write_scheduled_date).
    { time: time, slug: post['slug'], path: file, post: post, raw: raw }
  end.sort_by { |entry| entry[:time] }
end

# Whether anything has ever run the queue on this installation: the
# heartbeat publish-scheduled.sh leaves each time it is run (doctor reads
# the same file). A blog nobody has given a cron line has none.
def scheduler_ran?
  !Publishing.scheduler_last_run.nil?
end

# What is said about a post whose time has passed. Where a scheduler runs,
# the post is the scheduler's and the advice is to wait for it. Where
# nothing ever has, "wait for the cron" is advice to wait for something
# that will not come -- a blog set up to try things out has no cron, and
# its overdue post sat in the queue telling its author exactly that
# (Pavel, 8. 10. 2026). There the sentence says so and says what to do.
def queue_overdue_refusal
  t(scheduler_ran? ? 'cli.queue_swap_overdue' : 'cli.queue_swap_overdue_no_scheduler')
end

def queue_row(entry, index)
  time = entry[:time].getlocal.strftime(t('date_time_format'))
  overdue = entry[:time] <= Time.now ? "  #{t(scheduler_ran? ? 'cli.queue_overdue' : 'cli.queue_overdue_no_scheduler')}" : ''
  format('%2d.  %s  %s%s', index + 1, time, entry[:slug], overdue)
end

# Row selection, in both faces the pickers already have: the arrow-key
# menu in a terminal, a numbered list plus a read line when piped -- so
# the queue stays scriptable the same way everything else is.
#
# `initial:` is where the cursor opens. Piped input ignores it, the same
# way it ignores every other cursor: there the row is named by number.
def queue_pick(entries, initial: 0)
  rows = entries.each_with_index.map { |entry, i| queue_row(entry, i) }
  return Tui.menu(rows, hint: t('cli.queue_menu_hint'), initial: initial) if Tui.interactive?

  rows.each { |row| puts "  #{row}" }
  puts
  print t('cli.queue_pick_prompt')
  line = $stdin.gets&.strip.to_s
  puts
  index = line.to_i - 1
  line =~ /\A\d+\z/ && (0...entries.size).cover?(index) ? index : nil
end

# The whole queue as one screen: pick a post, act on it, come back to
# the list. Everything here changes only content JSON; the preview
# rebuild happens once, on the way out, not after every move -- with a
# multi-post reshuffle the intermediate states aren't worth a deploy
# each.
# PROTOTYPE (13 Aug 2026): the queue as a screen that stays put instead of
# a dialog that reprints itself. Every keypress used to leave another full
# copy of the queue in the scrollback -- twenty rows, a hint line and an
# action row, again and again, so five moves buried the terminal in five
# identical screens. Here the frame is repainted over itself and the
# terminal never scrolls.
#
# Deliberately NOT the alternate screen: see Tui.frame. The last frame
# stays on screen when the queue is left, and everything above it survives.
#
# What is prototype-grade and would need deciding before this spreads to
# the other screens:
#   * the size is re-read on every repaint, so a window resized WHILE the
#     screen waits for a key straightens out on the next keypress rather
#     than immediately -- no SIGWINCH handler yet
#   * messages the actions print are captured and shown on the frame's own
#     status line; anything printing more than one line ([p], [s], [n])
#     leaves the screen instead, runs as it always did, and waits for a key
#     before the frame comes back
#   * piped input keeps the old line-based path untouched, below
def cmd_queue
  return cmd_queue_screen if Tui.interactive?

  cmd_queue_lines
end

# The rows of one frame: heading, the window of the queue with the cursor,
# a status line for whatever the last action said, and the keys. Built as
# one array so Tui.frame can paint it in a single write -- a frame assembled
# with several prints flickers on a slow connection, which SSH from a phone
# certainly is.
def queue_frame_lines(entries, selected, offset, window, mode, status)
  lines = [Tui.paint(t('cli.props_queue_heading', count: entries.size), :bold), '']
  entries[offset, window].to_a.each_with_index do |entry, i|
    row = queue_row(entry, offset + i)
    lines << if (offset + i) == selected
               Tui.paint("› #{Tui.truncate_to_width(Tui.strip_ansi(row), Tui.term_width - 2)}", :invert)
             else
               "  #{Tui.truncate_ansi(row, Tui.term_width - 2)}"
             end
  end
  lines << ''
  # The status line only exists when it has something to say. Reserving a
  # row for it left three blank lines stacked under the list on every
  # ordinary frame, which reads as a gap rather than as breathing room.
  unless status.to_s.empty?
    lines << Tui.truncate_to_width(status.to_s, Tui.term_width)
    lines << ''
  end
  keys = mode == :list ? t('cli.queue_menu_hint') : with_carry_key(t('cli.queue_actions', slug: entries[selected][:slug]))
  rows = Tui.fold_prompt(Tui.paint(keys, :dim), Tui.term_width).lines.map(&:chomp)
  # The second value is how many rows at the end are the keys, so a window
  # too short for the frame drops queue rows rather than the way out.
  [lines + rows, rows.size + 1]
end

# Runs one of the actions that speak in a single line ([u], [d], [m]) and
# hands back what it said, so the frame can show it on its status line
# rather than letting it scroll the screen. $stdout is restored in an
# ensure because these actions can abort the process outright.
def queue_quiet_action(&block)
  buffer = StringIO.new
  original = $stdout
  $stdout = buffer
  result = block.call
  [result, buffer.string.lines.map(&:chomp).reject(&:empty?).last.to_s]
ensure
  $stdout = original
end

def cmd_queue_screen
  dirty = false
  said = false
  selected = 0
  offset = 0
  mode = :list
  status = ''

  Tui.screen do |screen|
  loop do
    entries = queue_entries
    if entries.empty?
      # No blank line of its own: the tail below writes the one blank line
      # this command ends with, whichever way the loop was left. Reached
      # only from a cleared screen (the first pass, or after screen.leave
      # published the last post), so there is no open frame row to close.
      puts t('cli.queue_empty')
      said = true
      break
    end

    selected = selected.clamp(0, entries.size - 1)
    # Six rows go to the heading, its blank line, the blank line under the
    # list and the keys block, which folds to two on a narrow terminal; the
    # rest is queue. Recomputed every frame, so a resized window is simply
    # the next frame with a different number of rows.
    window = [entries.size, [Tui.term_height - 7, 3].max].min
    offset = Tui.clamp_offset(selected, offset, window, entries.size)
    lines, keep = queue_frame_lines(entries, selected, offset, window, mode, status)
    screen.paint(lines, keep_last: keep)

    key = screen.key
    # A window resized while the screen waits repaints and changes nothing
    # else -- including the status line, which the user has not read yet
    # and did not ask to lose by dragging a corner.
    next if key == :resize

    status = ''

    if mode == :list
      case key
      when :up then selected = (selected - 1) % entries.size
      when :down then selected = (selected + 1) % entries.size
      when :page_up then selected = [selected - window, 0].max
      when :page_down then selected = [selected + window, entries.size - 1].min
      when :home then selected = 0
      when :end then selected = entries.size - 1
      when :enter then mode = :actions
      when :escape
        # Tui.frame ends its last row WITHOUT a newline so the cursor can
        # stand on it, and this is the one way out that leaves that frame
        # standing -- so everything said afterwards was printed onto the
        # keys line: "Esc zpětStiskni klávesu pro pokračování…". One
        # newline closes the row; the blank line every wizard-reachable
        # command ends with is written by the tail below.
        puts
        break
      end
      next
    end

    case key
    when 'u', 'd'
      moved, status = queue_quiet_action { queue_swap(entries, selected, selected + (key == 'u' ? -1 : 1)) }
      if moved
        dirty = true
        # The cursor travels with the post it just moved, the same rule the
        # line-based screen follows through queue_focus_index.
        selected += key == 'u' ? -1 : 1
      end
    when 'm'
      # The carry SCREEN must not run inside queue_quiet_action: that
      # redirects $stdout, and Tui.frame prints there -- so the screen was
      # painted into the buffer instead of onto the terminal and [m] looked
      # like a key that does nothing. Only the write afterwards is captured,
      # because only the write has a line to say.
      first_future = entries.index { |entry| entry[:time] > Time.now }
      if first_future.nil? || selected < first_future
        status = queue_overdue_refusal
      else
        target = queue_carry_screen(entries, selected, first_future, screen)
        if target && target != selected
          carried, status = queue_quiet_action { queue_carry_apply(entries, selected, target) }
          if carried
            dirty = true
            selected = target
          end
        end
      end
    when 'p', 's', 'n'
      # These print more than a frame can hold -- a publish announces, a
      # reschedule asks a question of its own. They get the terminal.
      screen.leave(t('cli.wizard_continue_prompt')) do
        dirty = true if queue_act_slow(entries, selected, key)
      end
      mode = :list
    when :enter, :escape then mode = :list
    end
  end
  end

  # The one blank line this command ends with. The rebuild opens with a
  # blank line of its own and closes with another after "Done:", so it is
  # only the silent way out that has to write one.
  # Esc out of a queue nobody touched leaves nothing to read, so the wizard
  # goes straight back to its menu (#85); a rebuild, or "the queue is
  # empty", keeps its pause.
  if dirty
    rebuild_and_deploy(t('cli.updating_preview'))
  else
    puts
    said ? nil : :nothing
  end
end

# The three actions that leave the screen. Split out of queue_act so the
# frame-based screen and the line-based one below run the same code for
# them rather than two copies that can drift.
def queue_act_slow(entries, index, key)
  entry = entries[index]
  case key
  when 'p'
    freed = entry[:time]
    publish_draft(entry[:slug], path: entry[:path])
    queue_offer_compact(freed, entries[(index + 1)..])
  when 's'
    puts
    prompt_and_schedule(entry[:path], entry[:post], raw: entry[:raw]) == true
  when 'n'
    # Only a write that happened frees the slot: a declined unschedule
    # falling through to this offer stacked two posts on one time.
    if unschedule_post(entry[:path], entry[:post], entry[:slug], raw: entry[:raw])
      queue_offer_compact(entry[:time], entries[(index + 1)..])
    end
  end
end

def cmd_queue_lines
  dirty = false
  focus = nil
  loop do
    entries = queue_entries
    if entries.empty?
      puts t('cli.queue_empty')
      puts
      break
    end

    puts Tui.paint(t('cli.props_queue_heading', count: entries.size), :bold)
    puts
    index = queue_pick(entries, initial: queue_focus_index(entries, focus))
    if index.nil?
      puts
      break
    end

    focus = { slug: entries[index][:slug], index: index }
    puts
    dirty = true if queue_act(entries, index)
  end

  rebuild_and_deploy(t('cli.updating_preview')) if dirty
end

# Where the cursor opens after an action, given the row it was on before.
# By SLUG rather than by position: [u] and [d] move the picked post, so its
# old row now holds the neighbour it traded with -- coming back by number
# would leave the cursor behind, and a second [u] would carry off the wrong
# post. Moving a post several slots is the ordinary case, and it used to
# mean walking down from the top of the queue for every single slot.
#
# The remembered position is the fallback for a post that has LEFT the
# queue ([p] publishes it, [n] returns it to drafts): there is no slug to
# find any more, and its row now belongs to whoever moved up into it, which
# is where the eye already is. Nearest-to-the-old-position among matches,
# because the same slug in two different years is ordinary here (the rest
# of this screen is careful about it too) and the first match may well be
# the other one.
def queue_focus_index(entries, focus)
  return 0 if focus.nil? || entries.empty?

  matches = entries.each_index.select { |i| entries[i][:slug] == focus[:slug] }
  return matches.min_by { |i| (i - focus[:index]).abs } unless matches.empty?

  focus[:index].clamp(0, entries.size - 1)
end

# Returns true when something changed that the closing rebuild must pick
# up. "Publish now" rebuilds inside publish_draft as always; only the
# compaction it may be followed by still needs the closing one.
# [m] joins the row only in a terminal: carrying a post is a screen, and a
# piped caller has [u] and [d], which need no screen at all. Inserted before
# [Enter] the way the versions key is, which is literal in every locale.
def with_carry_key(prompt)
  return prompt unless Tui.interactive?

  prompt.sub('[Enter]') { "#{t('cli.queue_action_carry')}[Enter]" }
end

def queue_act(entries, index)
  entry = entries[index]
  case (key = Tui.key_choice(with_carry_key(t('cli.queue_actions', slug: entry[:slug]))))
  when 'u' then queue_swap(entries, index, index - 1)
  when 'd' then queue_swap(entries, index, index + 1)
  # ⚠️ The ROUTE, not only the label. with_carry_key offers [m] on a
  # terminal alone -- carrying a post is a screen, and a piped caller has
  # [u] and [d], which need none -- but the route took 'm' from anybody.
  # A piped run that typed it fell into Tui.screen and died with ENOTTY
  # and forty lines of backtrace, over a key its own prompt had never
  # shown it, and exited 1 for a keystroke that would have done nothing.
  when 'm' then Tui.interactive? ? queue_carry(entries, index) : queue_unknown_key
  when 'p', 's', 'n' then queue_act_slow(entries, index, key)
  when '' then false
  else queue_unknown_key
  end
end

def queue_unknown_key
  puts t('cli.queue_unknown')
  puts
  false
end

# Runs a queue's writes in order -- under the lock, after checking every
# one of them -- and, when one dies partway, names what did and did not
# move before the failure travels on. The pre-flight below catches what it
# can SEE -- a stale file, a taken path -- and the lock keeps the one run
# that could invalidate an answer out of the gap between the checking and
# the writing. Neither reaches the rest: a full disk, a permission error
# or a Ctrl-C BETWEEN the writes is invisible to both, and the half-moved
# queue it leaves behind was only ever discovered by the cron publishing
# the wrong post. Nothing is rolled back: the disk that just refused one
# write is not owed a second chance with another, and a wrong guess
# here doubles the damage. rescue Exception, not StandardError, because
# the deaths this must outlive long enough to speak are exactly the
# other kinds: abort is SystemExit, Ctrl-C is Interrupt. Plain English
# rather than t() on purpose -- a report that only exists mid-crash
# must not itself be able to abort on a missing locale key -- and the
# times are the ISO form the JSON carries, since repairing that file by
# hand is what the report is for.
# A name for a file or directory stepping aside during a queue move:
# dotted (so no post glob sees it), suffixed (so nothing mistakes it for
# content), stamped with this process's pid and never an existing name --
# a leftover from a crashed run must not be renamed onto.
def park_name(dir, base, ext)
  n = 0
  loop do
    candidate = File.join(dir, ".#{base}.queue-move.#{Process.pid}#{n.zero? ? '' : "-#{n}"}#{ext}")
    return candidate unless File.exist?(candidate)

    n += 1
  end
end

# A finished mover getting out of a parked post's way: back to its own
# name, which the parking freed, and back to its own DATE with it
# whenever keeping the new one would leave the two of them on one
# address. That is precisely the swap parking exists for -- the pair
# share a slug, so a mover holding the partner's year is served exactly
# where the partner is about to be put back. The rescue used to keep the
# new date on the grounds that a file whose folder disagrees with its
# date is a state the engine reads correctly, which is true of one post
# and not of two: the queue's own recovery handed back an archive that
# will not build until somebody repairs it by hand.
#
# The original bytes go back, not a patched date: they are what was read
# before the prompt, so the post ends the run byte for byte as it was
# found. Answers whether it did -- a rename that could not be followed by
# the rewrite says no, since the post then still holds the date it moved
# to, and the report calls that "moved".
def step_back(owner, partner)
  File.rename(partner[:json_home], owner[:json_home])
  return false unless one_address?(owner, partner)

  AtomicWrite.write(owner[:json_home], owner[:raw] || JSON.pretty_generate(owner[:post]))
  true
rescue StandardError
  false
end

# Whether the mover, left at the date it has just moved to, would be
# served at the same address as the post about to be put back beside it.
# Asked of PostAddress, which is where the build asks it.
def one_address?(owner, partner)
  moved = owner[:post].merge('date' => owner[:target].iso8601)
  (PostAddress.collision_keys(moved) & PostAddress.collision_keys(partner[:post])).any?
end

# Whether a parked post can be put back where it came from. Not
# File.exist? on the name -- two posts collide on their ADDRESS, whatever
# folder they sit in -- so the question goes to the same guard the
# pre-flight uses. Anything it cannot answer counts as occupied: this
# runs while an exception is on its way out, and the one thing it must
# not do is add a second post to an address rather than leave a rescued
# one parked under a name that `check` reports.
def way_home_clear?(info)
  AddressGuard.occupant(info[:post], content_dir: CONTENT_DIR, slug: info[:slug],
                        except: info[:json_temp], path: info[:json_home]).nil?
rescue StandardError
  false
end

# Whether this mover's write is really standing at its destination.
# Existence is not the question: in the swap parking exists for, both
# posts answer to the same name, so the file at that address can just as
# well be the OTHER one -- put there by a mover, or by this recovery a
# moment ago. Asked against what the mover itself writes (the post with
# the target date on it), field for field, because being wrong here means
# removing the last copy of a post.
def landed_at_destination?(info)
  return false unless File.exist?(info[:dest_json])

  JSON.parse(File.read(info[:dest_json], encoding: 'utf-8')) ==
    info[:post].merge('date' => info[:target].iso8601, 'scheduled' => true)
rescue StandardError
  false
end

# The parked media and history of a mover that finished: they land at the
# year the post just moved to -- its own mover found nothing to carry,
# which was the point of parking them. Shared with the recovery, which
# reaches this same state whenever a write landed and only the delete
# behind it did not.
def settle_parked_side_cars(info)
  if info[:media_temp] && File.exist?(info[:media_temp])
    FileUtils.mkdir_p(File.dirname(info[:dest_media]))
    if Dir.exist?(info[:dest_media])
      # A genuine orphan sitting at the destination: merged, the way every
      # media move merges, never silently replaced.
      PostWriter.move_media_dir(info[:media_temp], info[:dest_media])
    else
      File.rename(info[:media_temp], info[:dest_media])
    end
  end
  return unless info[:versions_temp] && File.exist?(info[:versions_temp])

  # An orphaned history at the destination is somebody else's past -- the
  # same stance PostVersions.move takes, for the same reason.
  FileUtils.rm_rf(info[:dest_versions])
  FileUtils.mkdir_p(File.dirname(info[:dest_versions]))
  File.rename(info[:versions_temp], info[:dest_versions])
end

# A rename inside the recovery, which runs with an exception already on
# its way out. Answers whether it happened instead of raising: a raise
# from in here replaces the failure the author is about to read and takes
# the report with it -- and the report is the only place a parked copy is
# named out loud, so the run would end on a backtrace about a rename with
# not one word about any of the posts.
def try_rename(from, to)
  File.rename(from, to)
  true
rescue StandardError
  false
end

# Says false both when a move was not made and when the lock was somebody
# else's; QUEUE_MOVE[:busy] is how a caller with no screen tells the two.
QUEUE_MOVE = { busy: false }

def apply_queue_moves(moves)
  held = RunLock.hold(ROOT, label: 'queue') do
    # Checked here rather than in the three callers that used to each keep
    # a copy of this loop: above the lock these answers could stop being
    # true between the asking and the writing, and the thing that makes
    # them stop being true is not a person -- it is the publishing cron,
    # which runs every fifteen minutes and does not wait for anyone to
    # finish reading a screen. A tick landing in that gap publishes a due
    # post and then has a draft's schedule written back over it: state
    # reverted, announcement URL dropped, the same post queued to go out
    # (and be announced) a second time.
    #
    # The byte compare stays what it always was, and still earns its keep
    # inside the lock: it catches the tick that finished a moment BEFORE
    # the lock was taken, which no lock can do anything about.
    # Every file in this move is excused for every check: they are all
    # about to leave where they stand. A swap of two posts that share a
    # slug in two years has each one standing exactly where the other is
    # going, and asked one at a time it was refused as "resolve this
    # manually" -- a thing there was no way to resolve, since the two
    # posts are each other's obstacle.
    moving = moves.map { |entry, _| entry[:path] }
    landing = []
    moves.each do |entry, target|
      abort_if_post_changed(entry[:path], entry[:raw], entry[:post]['slug']) if entry[:raw]
      moved = entry[:post].merge('date' => target.iso8601)
      target_path = File.join(CONTENT_DIR, target.year.to_s, "#{entry[:post]['slug']}.json")
      taken = AddressGuard.occupant(moved, content_dir: CONTENT_DIR,
                                    slug: entry[:post]['slug'], except: moving,
                                    path: target_path)
      # ...which is why the moves are also checked against each OTHER: two
      # posts excused from each other's way must still not be walking to
      # the same place.
      taken ||= landing.find { |seen, keys| seen == target_path || (keys & PostAddress.collision_keys(moved)).any? }&.first
      abort t('cli.post_already_exists', slug: entry[:post]['slug'], path: taken) if taken

      landing << [target_path, PostAddress.collision_keys(moved)]
    end

    # A post standing where another one is going has to step aside first,
    # or the write that goes there overwrites it -- a swap of two posts
    # that share a slug in two years is exactly that, both ways round.
    # Only such a post is parked, so an ordinary swap writes precisely
    # what it always wrote; the name it parks under is not a post name
    # (leading dot, its own suffix, this process's pid), so nothing
    # looking for posts sees it and a leftover from a crashed run is
    # never renamed onto.
    #
    # THREE things step aside, not one. Media and edit history are keyed
    # by year/slug exactly like the post file, and the mover's own
    # machinery (Publishing.relocate_media) treats whatever it finds at
    # the destination as an orphan: it merged the two posts' pictures
    # into one directory and deleted the arriving post's version history
    # outright. Parked, each mover finds an empty destination and moves
    # nothing; the parked trees are put down at their DESTINATION year
    # once every write has landed.
    wanted = landing.map { |target_path, _| File.expand_path(target_path) }
    parked = []
    done = 0
    moving = false
    begin
      # Inside the begin on purpose: a parking rename that fails halfway
      # (a read-only year folder, a full disk) must put the already-parked
      # posts back before this leaves, or a post ends the run hidden under
      # a name nothing looks for, with the archive certifying itself sound.
      moves.each_with_index do |(entry, target), i|
        next unless wanted.each_with_index.any? { |w, j| j != i && w == File.expand_path(entry[:path]) }

        slug = entry[:post]['slug']
        year = File.basename(File.dirname(entry[:path]))
        dest_year = target.year.to_s
        info = {
          slug: slug,
          # What the file said before it was touched, and where it was
          # going: between them they are what puts a post back exactly as
          # it was found -- see step_back, which needs the date as well as
          # the name.
          index: i,
          post: entry[:post],
          raw: entry[:raw],
          target: target,
          json_temp: park_name(File.dirname(entry[:path]), File.basename(entry[:path], '.json'), '.json'),
          json_home: entry[:path],
          dest_json: File.join(CONTENT_DIR, dest_year, "#{slug}.json"),
          media_home: File.join(MEDIA_DIR, year, slug),
          dest_media: File.join(MEDIA_DIR, dest_year, slug),
          versions_home: File.join(PostVersions.versions_root(CONTENT_DIR), year, slug),
          dest_versions: File.join(PostVersions.versions_root(CONTENT_DIR), dest_year, slug)
        }
        File.rename(entry[:path], info[:json_temp])
        entry[:path] = info[:json_temp]
        parked << info
        if Dir.exist?(info[:media_home])
          info[:media_temp] = park_name(File.dirname(info[:media_home]), slug, '')
          File.rename(info[:media_home], info[:media_temp])
        end
        if Dir.exist?(info[:versions_home])
          info[:versions_temp] = park_name(File.dirname(info[:versions_home]), slug, '')
          File.rename(info[:versions_home], info[:versions_temp])
        end
      end

      moving = true
      moves.each do |entry, target|
        yield entry, target
        done += 1
      end
    rescue Exception
      # Everything parked and not yet consumed goes back under its own
      # name before this leaves. The one shape that needs care is the one
      # parking exists for: a finished mover's write is standing exactly
      # where a parked post used to -- so the finished file steps back to
      # ITS own name (which the parking freed) and, when it has to, to its
      # own date with it. Only then is the way home asked about, and only
      # if it is still blocked does the parked copy stay -- named out loud
      # rather than left for nobody to find.
      stranded = []
      # What each post ended up doing, written down as it happens. The
      # report at the bottom used to work this out afterwards -- from how
      # far the loop got, and from whether entry[:path] was still there --
      # and both answers are wrong here: the recovery moves files of its
      # own, and in a swap the two posts share every path there is, so
      # nothing on disk can be asked which of them it belongs to.
      landed = moves.each_index.map { |i| i < done ? :moved : :home }
      # The mover that finished and was not tidied up after: its write
      # landed and only the delete behind it did not, so what stands under
      # its parking name is a copy of a post that is already where it was
      # asked to go. `done` cannot see that -- the exception came out of
      # that very delete, so the loop never counted the move. Settled
      # before anything else reads the disk, because left standing the
      # loop below takes the leftover for a post that never moved: it
      # calls a finished mover "see below" and sends the author to rename
      # the copy over the post that did move.
      #
      # Exactly one mover can be in that state, and it is `moves[done]` --
      # the one that was running. Asked that narrowly on purpose: two posts
      # can be identical but for the date the move rewrites, and then "the
      # destination holds this post" is true of a file the mover never
      # wrote. Both halves have to hold, or the wrong copy is the one that
      # gets removed.
      parked.each do |info|
        next unless moving && info[:index] == done
        next unless File.exist?(info[:json_temp]) && landed_at_destination?(info)

        info[:settled] = true
        landed[info[:index]] = :moved
        begin
          File.delete(info[:json_temp])
          settle_parked_side_cars(info)
        rescue StandardError
          # Even the tidying can fail -- the disk that brought us here is
          # still full. Whatever is left under a parking name gets a row
          # of its own rather than a raise on the way out.
          left = [%i[json_temp dest_json], %i[media_temp dest_media], %i[versions_temp dest_versions]]
          left.each do |temp_key, dest_key|
            temp = info[temp_key]
            next unless temp && File.exist?(temp)

            stranded << [info[:slug], temp, info[dest_key], File.exist?(info[dest_key])]
          end
        end
      end
      parked.each do |info|
        next if info[:settled]

        if File.exist?(info[:json_temp])
          # A finished mover standing exactly where this post came from,
          # with its own name free to go back to. Gets out of the way
          # first -- and if it went back whole, it is not "moved" any more.
          owner = parked.find { |q| q[:dest_json] == info[:json_home] }
          in_the_way = owner && File.exist?(info[:json_home]) && !File.exist?(owner[:json_home])
          landed[owner[:index]] = :home if in_the_way && step_back(owner, info)

          # The name being free is not the same question as the address
          # being free, and it is the address the build refuses to build
          # two of -- so it is the one asked here, by the guard that
          # answers it everywhere else. Asking about the name alone is
          # how this recovery used to put a parked post back beside a
          # mover that was serving the same address from another folder.
          home_clear = way_home_clear?(info)
          if home_clear && try_rename(info[:json_temp], info[:json_home])
            landed[info[:index]] = :home
          else
            landed[info[:index]] = :parked
            # The last field is what the row is allowed to advise. A clear
            # way home means the rename merely failed, and doing it by
            # hand is exactly right; a blocked one means something else is
            # served at that address, and the instruction has to be the
            # careful one -- this file can be the only copy of its post.
            stranded << [info[:slug], info[:json_temp], info[:json_home], !home_clear]
          end
        end
        [%i[media_temp media_home], %i[versions_temp versions_home]].each do |temp_key, home_key|
          temp = info[temp_key]
          next unless temp && File.exist?(temp)

          taken = File.exist?(info[home_key])
          stranded << [info[:slug], temp, info[home_key], taken] if taken || !try_rename(temp, info[home_key])
        end
      end
      if done.positive? || landed.include?(:moved) || stranded.any?
        warn ''
        warn t('cli.queue_move_failed')
        # The dates stay ISO on purpose: this list is read with a file
        # manager open next to it, and the folder they name is the year
        # in the timestamp, not whatever the locale's date_format writes.
        #
        # Every row comes off `landed`, which the recovery kept as it
        # went. "see below" is one of those answers rather than a guess,
        # so it can no longer be printed for a post with nothing below it
        # -- which is what a mover put back under its own name got, while
        # the one the recovery had stepped back was still being announced
        # as moved to the date it no longer holds.
        moves.each_with_index do |(entry, target), i|
          state = case landed[i]
                  when :moved then t('cli.queue_move_moved', date: target.iso8601)
                  when :parked then t('cli.queue_move_see_below')
                  else t('cli.queue_move_stayed', date: entry[:time].iso8601)
                  end
          warn "  '#{entry[:slug]}' -- #{state}"
        end
        stranded.each do |slug, temp, home, blocked|
          # Asked again here rather than only where the row was made: the
          # recovery goes on moving files after a strand is recorded, so a
          # name that was free then can be occupied by the time this is
          # read -- and "rename it back" is an instruction to overwrite
          # whatever got there in between.
          note = if blocked || File.exist?(home)
                   t('cli.queue_move_blocked', temp: temp, home: home)
                 else
                   t('cli.queue_move_stranded', temp: temp, home: home)
                 end
          warn "  '#{slug}' -- #{note}"
        end
        warn ''
      end
      raise
    end
    # The mover writes its new file and deletes the one it came from; a
    # parking name left behind would be a duplicate of a post that is now
    # somewhere else.
    parked.each do |info|
      File.delete(info[:json_temp]) if File.exist?(info[:json_temp])
      begin
        settle_parked_side_cars(info)
      rescue SystemCallError => e
        # The posts themselves are already where they belong; only a
        # side-car is still under its parking name. Said out loud with
        # both paths -- and `check` reports a leftover parking name as an
        # error, so even a message lost to a closed terminal resurfaces.
        [%i[media_temp dest_media], %i[versions_temp dest_versions]].each do |temp_key, dest_key|
          temp = info[temp_key]
          next unless temp && File.exist?(temp)

          warn "'#{info[:slug]}': #{e.message} -- its files are rescued at #{temp}; move them to #{info[dest_key]} yourself"
        end
      end
    end
    true
  end
  return true unless held == RunLock::BUSY

  # Nothing was written and nothing is broken -- the run in the way is
  # almost always the publishing cron, which is gone within a minute. The
  # queue is re-read on the next frame anyway, so trying again costs a
  # keypress. (RunLock says the same thing on stderr, naming the holder;
  # this line is the one the queue screen can put on its status row.)
  QUEUE_MOVE[:busy] = true
  puts t('cli.queue_busy')
  puts
  false
end

# Picking the post up and carrying it, instead of trading places with one
# neighbour at a time. The arrows move the post itself through the queue --
# on screen and in memory -- and nothing is written until Enter puts it
# down. Esc walks away and the queue is exactly as it was.
#
# The times do not travel with it. A queue of twenty slots stays those
# twenty slots; carrying a post from the eighth to the second means the six
# in between each step back one slot, which is the rule [u] already
# follows, applied to a whole run at once. That is what lets this be a
# single confirmed write instead of a write per slot: the set of occupied
# times is identical before and after, only the posts sitting in them
# differ.
#
# A post whose time has passed is off limits at both ends, for the reason
# queue_swap gives -- the cron owns it now, and handing another post that
# time would schedule it into the past.
def queue_carry(entries, index)
  first_future = entries.index { |entry| entry[:time] > Time.now }
  if first_future.nil? || index < first_future
    puts queue_overdue_refusal
    puts
    return false
  end

  target = Tui.screen { |screen| queue_carry_screen(entries, index, first_future, screen) }
  # The carry screen ends on a frame, whose last row Tui.frame leaves open
  # for the cursor to stand on -- so the line the write reports below was
  # printed onto the carry hint. cmd_queue_screen needs no such thing: it
  # repaints over the frame instead of printing under it.
  puts
  return false if target.nil? || target == index

  queue_carry_apply(entries, index, target)
end

# The write half, split from the screen half so a caller that has already
# painted its own frame (cmd_queue_screen) can run the two apart -- the
# screen has to reach the terminal, the write only has a line to report.
def queue_carry_apply(entries, index, target)
  order = entries.dup
  order.insert(target, order.delete_at(index))
  times = entries.map { |entry| entry[:time] }
  moves = order.each_with_index.filter_map do |entry, i|
    [entry, times[i]] unless entry[:time] == times[i]
  end

  # Every half is checked before any of it is written, and both halves of
  # that happen under the lock -- see apply_queue_moves, which holds it and
  # does the checking. Here the run is longer than a swap's, so a failure
  # partway through would leave more of the queue half-moved.
  applied = apply_queue_moves(moves) do |entry, target_time|
    write_scheduled_date(entry[:path], entry[:post], target_time, raw: entry[:raw])
  end
  return false unless applied
  puts Tui.paint(t('cli.queue_carried', slug: entries[index][:slug], position: target + 1,
                                        date: times[target].getlocal.strftime(t('date_time_format'))), :green)
  puts
  true
end

# Draws the queue with one post held under the cursor and returns the
# position it was put down at, or nil on Esc. Its own repaint loop rather
# than Tui.menu, because the rows themselves reorder as the post travels --
# a menu moves a cursor over a fixed list, and this moves the list.
#
# Piped callers never reach here: [m] is offered only in a terminal, and
# scripted reordering has [u]/[d], which need no screen at all.
def queue_carry_screen(entries, index, first_future, screen)
  target = index
  offset = 0

  loop do
    window = [entries.size, [Tui.term_height - 7, 3].max].min
    order = entries.dup
    order.insert(target, order.delete_at(index))
    offset = Tui.clamp_offset(target, offset, window, entries.size)

    # The same frame the queue screen paints, so picking a post up does not
    # move anything on screen except the post itself -- the heading stays on
    # its row, the list stays in its rows, only the hint at the bottom
    # changes to say what the arrows now do.
    lines = [Tui.paint(t('cli.props_queue_heading', count: entries.size), :bold), '']
    order[offset, window].to_a.each_with_index do |entry, i|
      row = queue_row(entry, offset + i)
      lines << if (offset + i) == target
                 Tui.paint("⇅ #{Tui.truncate_to_width(Tui.strip_ansi(row), Tui.term_width - 2)}", :invert)
               else
                 "  #{Tui.truncate_ansi(row, Tui.term_width - 2)}"
               end
    end
    lines << ''
    lines << Tui.paint(Tui.truncate_to_width(t('cli.queue_carry_hint'), Tui.term_width), :dim)
    screen.paint(lines)

    case screen.key
    when :resize then next
    # No wraparound: carrying a post off the top and having it appear at the
    # bottom is a move nobody meant to make, and unlike a cursor this one
    # writes to disk when it lands.
    when :up then target = [target - 1, first_future].max
    when :down then target = [target + 1, entries.size - 1].min
    when :home then target = first_future
    when :end then target = entries.size - 1
    when :enter then return target
    when :escape then return nil
    end
  end
end

# Moving a post earlier or later means exchanging times with its
# neighbour: the set of occupied slots never changes, only which post
# sits in which -- so a hand-picked 14:17 stays a 14:17, it just gets a
# different post. A neighbour whose time already passed is off limits:
# giving another post that time would schedule it into the past, and the
# cron owns it now anyway.
def queue_swap(entries, index, other_index)
  unless (0...entries.size).cover?(other_index)
    puts t(other_index.negative? ? 'cli.queue_already_first' : 'cli.queue_already_last')
    puts
    return false
  end

  entry, other = entries[index], entries[other_index]
  if entry[:time] <= Time.now || other[:time] <= Time.now
    puts queue_overdue_refusal
    puts
    return false
  end

  # Both halves are checked BEFORE either is written (in apply_queue_moves,
  # under the lock). write_scheduled_date aborts the process on a stale
  # file or a target path that is taken, and a swap is two independent
  # writes -- so an abort on the second left the first applied: the moved
  # post sat on a slot the un-moved post still held, and the cron published
  # both. In the [u] direction the surviving half moved the picked post
  # EARLIER, publishing it months before the date that had just been
  # confirmed, with nothing on screen but the abort. A same-slug-in-two-
  # years collision makes that deterministic, and the engine treats those
  # as ordinary.
  moves = [[entry, other[:time]], [other, entry[:time]]]
  applied = apply_queue_moves(moves) do |e, target|
    write_scheduled_date(e[:path], e[:post], target, raw: e[:raw])
  end
  return false unless applied
  puts Tui.paint(t('cli.queue_swapped', slug: entry[:slug],
                                        date: other[:time].getlocal.strftime(t('date_time_format'))), :green)
  puts
  true
end

# After a post leaves the queue its time is free again, and the posts
# behind it can each step forward into the gap -- every one takes over
# its predecessor's time, so again no slot appears or disappears. Asked,
# never automatic: a hand-picked date further down may be deliberate (an
# anniversary post), and moving it unasked would break the scheduler's
# one promise -- nothing moves a post's time except the author. A gap in
# the past offers nothing: stepping into it would publish immediately.
def queue_offer_compact(freed_time, rest)
  rest = Array(rest)
  return false if rest.empty? || freed_time <= Time.now

  answer = Tui.key_choice(t('cli.queue_compact_prompt', count: rest.size))
  return false unless Tui.yes?(answer)

  compact_queue(freed_time, rest).positive?
end

# The shift itself, for the screen above and for a program that answered
# the question with a flag. How many posts moved, 0 when nothing did.
def compact_queue(freed_time, rest)
  rest = Array(rest)
  return 0 if rest.empty? || freed_time <= Time.now

  times = [freed_time] + rest.map { |entry| entry[:time] }
  # The whole loop is checked before the first write, for the reason
  # queue_swap is: write_scheduled_date ABORTS the process, and an abort
  # partway through N writes left the queue half-shifted -- some posts
  # moved forward, some not -- while the message on the way out says
  # nothing was saved. (Both the checking and the writing are in
  # apply_queue_moves now, which does them holding the cron's lock.)
  applied = apply_queue_moves(rest.each_with_index.map { |entry, i| [entry, times[i]] }) do |entry, target|
    entry[:path] = write_scheduled_date(entry[:path], entry[:post], target, raw: entry[:raw])
  end
  return 0 unless applied
  puts Tui.paint(t('cli.queue_compacted'), :green)
  puts
  rest.size
end

# The reverse of publish_draft: moves a published post back to draft. Also
# deletes its associated Mastodon toot (by design -- otherwise a link to a
# nonexistent page would hang around the web until the post is republished),
# and resets created_at to the current date, so the post behaves as
# "untouched" -- the next publish_draft therefore gives it a new date (now),
# same as a freshly-created draft, instead of the old one it first went out
# under.
def cmd_unpublish(slug)
  path = find_post_path(slug)
  abort t('cli.post_not_found', slug: slug) unless path

  post = JSON.parse(File.read(path, encoding: 'utf-8'))
  if draft?(post)
    puts t('cli.already_draft', slug: slug, url: draft_url(post))
    puts
    return
  end

  puts "#{post['date']}  #{post['title']}"
  print t('cli.confirm_unpublish', slug: slug)
  confirmation = $stdin.gets&.strip
  unless confirmation == slug
    puts t('cli.cancelled')
    puts
    return
  end

  path, = unpublish_post(path, post, slug)
  puts t('cli.reverted_to_draft', path: path)

  final_slug = File.basename(path, '.json')
  unless rebuild_and_deploy(t('cli.updating_preview'))
    warn t('cli.draft_saved_preview_pending', slug: final_slug)
    warn ''
    return
  end

  draft_decision_loop(final_slug, path: path)
end

# The move back to draft itself, shared with `unpublish --json`: the
# announcements taken down, the state and the vacated address recorded.
# Returns the path and the announcement addresses that could NOT be
# deleted and so stay on the post.
def unpublish_post(path, post, slug)
  # A toot still owed for this publication is owed no more: the post is a
  # draft, and a later publish decides about its own announcement.
  Publishing.settle_announcement(path)
  toot_gone, skeet_gone = retract_announcements(post)

  updated = post.merge('state' => DRAFT, 'draft_token' => SecureRandom.hex(8), 'created_at' => post['date'],
                       # The address this post just vacated. If it publishes again under a
                       # different slug (renamed while a draft), Publishing.publish turns
                       # this into a former_slugs redirect -- otherwise the old public URL
                       # would 404 with no trace, exactly what renames promise not to do.
                       # Publishing back under the same address just consumes the marker.
                       'unpublished_from' => PostAddress.vacated_marker(post, slug: slug))
  # Kept when the delete failed, so the address survives to be retried --
  # and so a re-publish can see there is already an announcement out there.
  kept = []
  if toot_gone
    updated.delete('mastodon_url')
  else
    warn t('cli.announcement_kept', url: post['mastodon_url'])
    kept << post['mastodon_url']
  end
  if skeet_gone
    updated.delete('bluesky_url')
    updated.delete('bluesky_uri')
  else
    warn t('cli.announcement_kept', url: post['bluesky_url'])
    kept << post['bluesky_url']
  end
  AtomicWrite.write_json(path, updated)
  [path, kept]
end

# --- properties and actions ------------------------------------------
#
# One place that answers "what is the state of this post, and what can be
# done TO it" -- as opposed to editing its text. Attributes (type, tags,
# the pin) are shown but deliberately not edited here: they live in the
# frontmatter of `edit`, prefilled with their current values, one
# keystroke away from the text they describe. The actions are the guarded
# operations that each used to be its own wizard menu item -- gathering
# them under the post is what let the menu shrink to activities.

# Where this post will actually STAND in its series, and how many parts
# that series has -- or nil when it is in none, or when the archive cannot
# be read for one.
#
# A number is a claim, not a position: series_in_order INSERTS a numbered
# part at the slot it names among the unnumbered ones, so a claim the
# series cannot honour -- two posts saying "2", a number past the end, a
# hand-edited 0 -- comes out as some other number on the page. That is the
# whole reason this exists. Asked of the same function the build and the
# draft preview ask, so all three say one thing about one series.
#
# Costs a walk over the archive, which is why nothing above it does: only
# a post that is IN a series pays, and an archive without series never
# calls this at all. The post in hand rather than its file, because it may
# carry an unsaved change -- and it is put back at its own path, so that
# the identity lookup below finds this object and not its copy on disk.
#
# Anything unreadable -- a sibling with a broken date, a file half-written
# by another process -- gives up and says nothing. A props screen must not
# fail to draw because some other post is ill.
def series_position(post, path)
  slug = Series.series_slug_of(post)
  return nil if slug.nil?

  published = []
  PostWriter.each_post do |other_path, other|
    next if draft?(other) || other_path == path

    published << other if Series.series_slug_of(other) == slug
  end

  # A draft is placed the way its preview places it: by the ordering when
  # it carries a number, and last when it does not -- publishing stamps an
  # untouched draft with that moment, so its date is not the date the page
  # will order it by. See the draft branch of series_note in the build.
  if draft?(post) && Series.part_number(post['series_part']).nil?
    return [published.size + 1, published.size + 1]
  end

  ordered = Series.series_in_order(published + [post])
  at = ordered.index { |p| p.equal?(post) }
  return nil if at.nil?

  [at + 1, ordered.size]
rescue StandardError
  nil
end

# Returns the row rather than printing it, so the same builder serves both
# faces: the frame collects the rows, the piped path prints them.
# "Nový Sean.cz" on its own, or "Nový Sean.cz, part 3" where the post
# claims a position of its own -- the number means nothing without the
# name beside it.
#
# And where the claim and the position differ, BOTH, because each answers a
# different question: the number is what to correct, the position is what a
# reader gets. Showing only the number left this screen agreeing with the
# file and disagreeing with the page -- two parts both told "part 2" here
# while the site called one of them the third -- and showing only the
# position would hide the typo that caused it.
def series_label(post, path = nil)
  name = post['series'].to_s.strip
  return nil if name.empty?

  part = post['series_part']
  return name if part.to_s.empty?

  label = t('cli.props_series_part', name: name, part: part)
  position, total = path ? series_position(post, path) : nil
  return label if position.nil? || position.to_s == part.to_s.strip

  key = draft?(post) ? 'cli.props_series_part_after' : 'cli.props_series_part_moved'
  t(key, label: label, position: position, total: total)
end

def props_line(key, value)
  return nil if value.to_s.empty?

  format('  %-12s %s', t("cli.props_label_#{key}"), value)
end

# The frame truncates every row to the window, and at 80 columns what went
# was the end of the preview address -- the one row on this screen that is
# there to be opened (second trial, 25. 9. 2026). A plain row too wide for
# the window goes on under its value instead; painted rows are left as
# they are, since their escape codes would be counted as text.
PROPS_VALUE_COLUMN = 15

def props_fold(lines, width)
  lines.flat_map do |line|
    next [line] if line.is_a?(Tui::Whole) || line.include?("\e") || Tui.display_width(line) <= width || width <= PROPS_VALUE_COLUMN + 10
    # A label longer than its column pushed the value right; cut there
    # and the label would be split instead.
    next [line] unless line[PROPS_VALUE_COLUMN - 1] == ' '

    head = line[0, PROPS_VALUE_COLUMN]
    pieces = Tui.wrap_to_width(line[PROPS_VALUE_COLUMN..].to_s, width - PROPS_VALUE_COLUMN)
    ["#{head}#{pieces.first}"] + pieces.drop(1).map { |piece| (' ' * PROPS_VALUE_COLUMN) + piece }
  end
end

# The post's languages on one line, the site's own first: it is the one
# every other is a translation OF, and it always has words.
def languages_summary(post)
  langs = other_languages
  return nil if langs.empty?

  marks = { written: '✅', started: '◐', none: '·' }
  own = SiteConfig.get('site', 'lang', default: 'en').to_s
  named = (["✅ #{language_name(own)}"] +
           langs.map { |lang| "#{marks[language_state(post, lang)]} #{language_name(lang)}" }).join('  ')
  # Named while they fit on the line, counted when they stop -- the rule
  # the old addresses on this screen already keep. A site publishing six
  # languages would otherwise push the rows under it off the screen, and
  # the picker one keypress away says the same thing with room to spare.
  return named if named.length <= 58

  states = langs.map { |lang| language_state(post, lang) }.tally
  ["✅ #{states.fetch(:written, 0) + 1}", "◐ #{states.fetch(:started, 0)}", "· #{states.fetch(:none, 0)}"].join('  ')
end

def props_title(post)
  post['title'] || post['content'].find { |b| b['type'] == 'text' }&.fetch('text', '')&.slice(0, 60) || post['slug']
end

# The props actions that write the captured post back ([s]/[n]/[r]/[c])
# each run this first: if the file changed since the dialog read it, the
# capture is stale and writing it would clobber whatever changed it (the
# cron, another session). Refusing is the only safe answer -- the two
# versions can't be merged -- and it's the same guard edit_post uses.
def abort_if_post_changed(path, original_raw, slug)
  return if File.exist?(path) && File.read(path, encoding: 'utf-8') == original_raw

  abort t('cli.post_changed_while_editing', slug: slug)
end

# Everything above the keys, as rows. Built once and used by both faces:
# the frame paints them, the piped path prints them.
# No leading blank row: in the scrolling dialog one separated the title
# from whatever was printed before it, and the piped path below still adds
# it. At the top of a frame it is just a gap.
def props_frame_lines(post, path, slug, year)
  lines = ["  #{Tui.paint(props_title(post), :bold)}",
           "  #{draft?(post) ? t('cli.props_draft_banner') : PostAddress.path(post).sub(%r{\A/}, '')}", '']
  if draft?(post)
    # Where the draft can be read. Until now only the dialog after a save
    # said so, which made editing the one way to look at a draft; the
    # address is the draft's, whatever else this screen is for. [q] shows
    # it as a QR code for a phone -- too tall to stand in the frame.
    # Whole: the one row here that is meant to be opened, so the frame
    # lets the terminal wrap it instead of cutting or folding it.
    preview = props_line('preview', props_preview_url(post))
    lines << (preview && Tui::Whole.new(preview))
    # No created/date line for a plain draft, on purpose: a draft has no
    # time -- its date is set by publishing or scheduling, and showing
    # anything earlier would suggest it means something.
    lines << props_line('scheduled', post['scheduled'] ? post_time!(post).getlocal.strftime(t('date_time_format')) : nil)
  else
    lines << props_line('state', t('cli.props_state_published', date: post_time!(post).getlocal.strftime(t('date_time_format'))))
  end
  lines << props_line('type', ContentType.dominant(post))
  lines << props_line('tags', (post['tags'] || []).join(', '))
  # Shown because it can now be changed from here: a field the dialog can
  # set and does not show is a field somebody sets twice.
  lines << props_line('series', series_label(post, path))
  lines << props_line('pinned', truthy_frontmatter?(post['pinned']) ? t('cli.props_pinned_yes') : nil)
  # The same two predicates the announcer uses, so this screen predicts
  # what publish will DO rather than re-deriving it: announcement_url is
  # not fooled by an empty string and sees all three fields, unlisted?
  # reads the flag as broadly as the builder that hides the post.
  lines << props_line('unlisted', Publishing.unlisted?(post) ? t('cli.props_unlisted_yes') : nil)
  # Which languages this post is readable in -- only where there is more
  # than one, so a site that publishes one sees the screen it always saw.
  # The marks are the ones `check --languages` prints and the picker
  # shows, because three notations for three states is two too many.
  lines << props_line('languages', languages_summary(post))
  announced = Publishing.announcement_url(post)
  # An unlisted draft used to be told "goes out when the post publishes",
  # which was both a false promise and the wrong way round: an unlisted post
  # is never announced, so the line has to say that rather than leave the
  # author expecting a toot that will not come -- or worse, believing one is
  # owed and going to look for why it failed.
  # ...and a site with no network at all is told so too: "goes out when the
  # post publishes" was said on a site that announces nowhere, and publish
  # then said the opposite. doctor has the sentence right; so does this.
  lines << props_line('announced', if announced then announced
                                   elsif SiteConfig.comment_network.nil?
                                     t('cli.props_announces_nowhere')
                                   elsif Publishing.unlisted?(post)
                                     t('cli.props_announces_never_unlisted')
                                   elsif !Publishing.announces?
                                     t('cli.props_announces_no_secret', value: Publishing.network_secret)
                                   elsif draft?(post) then t('cli.props_announces_on_publish')
                                   else t('cli.props_not_announced')
                                   end)
  # Old addresses are counted, not listed: a post renamed a few times
  # would push everything else off the screen, and the list is one
  # keypress away in [a].
  addresses = address_entries(post).size
  lines << props_line('addresses', addresses.positive? ? t('cli.props_addresses_count', count: addresses) : nil)
  lines.compact!
  # The whole queue, after the property list rather than inside it: it is
  # a block, not a field, and until now the only way to see what goes out
  # when was opening every draft in turn -- which is also how an offered
  # slot could look like the wrong one.
  if post['scheduled'] && (queue = scheduled_entries.sort_by(&:first)).size > 1
    lines << ''
    lines << Tui.paint(t('cli.props_queue_heading', count: queue.size), :dim)
    queue.each do |time, queued_slug|
      mark = queued_slug == post['slug'] ? '→' : ' '
      lines << "  #{mark} #{time.getlocal.strftime(t('date_time_format'))}  #{queued_slug}"
    end
  end
  lines << ''
  lines << Tui.paint(t('cli.props_attributes_hint'), :dim)
  lines << ''
  lines
end

# The keys row for the post as it stands: which three of the six shapes it
# is (draft, scheduled, published, announced or not) decides the wording,
# and [v] joins only when there is a version to restore.
def props_prompt(post, path, slug, network_label)
  key = if draft?(post)
          post['scheduled'] ? 'cli.props_actions_scheduled' : 'cli.props_actions_draft'
        elsif network_label
          'cli.props_actions_published'
        else
          'cli.props_actions_published_plain'
        end
  with_qr_key(with_versions_key(t(key, network: network_label), path, slug), post)
end

# The question before [p] publishes from this screen, with the part that
# cannot be undone said first when there is one.
def props_confirm_publish(post, network_label)
  puts
  if network_label && Publishing.announces? && !Publishing.unlisted?(post)
    puts Tui.paint(t('cli.props_publish_announces', network: network_label), :yellow)
  end
  Tui.yes?(Tui.key_choice(t('cli.props_publish_confirm', slug: post['slug']), escape: 'n'))
end

# The draft's address on this screen. Under the placeholder base URL the
# site is not online anywhere yet, and the address that works is the local
# preview's -- the same one the save dialog's hint names.
def props_preview_url(post)
  return "http://localhost:#{LOCAL_PREVIEW_PORT}#{draft_path(post)}" if placeholder_base_url?

  draft_url(post)
end

# The same for a translation of a draft -- nil when the post is not a
# draft or has no words in the language, where there is nothing to look at.
# Only where the build makes a page of it: a translation with words in it
# (Translations.written?) -- a title alone is saved, and stands nowhere --
# and on a site with an address, as url_for_json answers "" without one.
# The address was said for both, and led to "nothing here".
def translation_preview_url(post, lang)
  return nil unless draft?(post) && Translations.written?(post.dig('translations', lang))
  return nil if SITE_BASE_URL.to_s.empty?

  site_path = translation_draft_path(post, lang)
  return "http://localhost:#{LOCAL_PREVIEW_PORT}#{site_path}" if placeholder_base_url?

  "#{SITE_BASE_URL.to_s.chomp('/')}#{site_path}"
end

# [q] only where a QR code can do its job: a draft, in a terminal, on a
# site with a real address. A phone that scans example.com or localhost
# lands on a domain this author does not own, or on itself.
def props_qr_available?(post)
  draft?(post) && Tui.interactive? && !placeholder_base_url?
end

def with_qr_key(prompt, post)
  return prompt unless props_qr_available?(post)

  prompt.sub('[Enter]') { "#{t('cli.props_action_qr')}[Enter]" }
end

# The QR code for the draft, with its address over it -- the same three
# rows the save dialog prints, on a screen of their own.
def props_show_qr(post)
  qr = QrCode.render(draft_url(post))
  puts
  puts Tui.paint(t('cli.preview_label', url: draft_url(post)), :cyan)
  return unless qr

  puts
  puts qr
  puts Tui.paint(t('cli.qr_hint'), :dim)
end

# "Not understood, try ..." -- listing the keys the row above is OFFERING,
# read out of that row rather than out of a second, hand-kept sentence.
# The two drifted: [v] (older versions) is added to the row only when the
# post has versions, and [t] only on a site with a network, and neither
# was ever named here.
def props_unknown(prompt)
  keys = prompt.scan(/\[([a-z])\]/).flatten
  t('cli.props_unknown', keys: keys.join(' / '))
end

def cmd_props(slug)
  return Tui.screen { |screen| props_loop(slug, screen) } if Tui.interactive?

  props_loop(slug, nil)
end

# Runs an action that speaks for itself. On a frame it takes the terminal
# and gives it back; piped it simply runs, which is what it always did.
def props_run(screen, &block)
  return block.call unless screen

  screen.leave(t('cli.wizard_continue_prompt'), &block)
end

# Leaving the dialog. Tui.frame ends its last line without a newline
# (deliberately -- see the comment there), so a frame left standing has its
# keys row still open, and the wizard's "press a key" was printed onto it:
# "[Enter] zpět: Stiskni klávesu pro pokračování…". That first newline
# closes the row; the piped face has already closed its own. The second is
# the blank line every wizard-reachable command ends with.
def props_close(screen)
  puts if screen
  puts
end

# One loop for both faces. The actions are the point of this dialog and
# there is no version of "keep them in step" that survives two copies of
# this case statement, so the difference between a frame and a scroll is
# confined to how the rows get on screen and how the key comes back.
def props_loop(slug, screen)
  network = SiteConfig.comment_network
  network_label = { mastodon: 'Mastodon', bluesky: 'Bluesky' }[network]

  loop do
    path = find_post_path(slug)
    abort t('cli.post_not_found', slug: slug) unless path

    # Read once per redraw, and kept to compare against just before any
    # action writes it back. The dialog can sit at its prompt for minutes
    # while the scheduled-publish cron runs every 15 -- so a captured post
    # can be stale by the time [s]/[n]/[r]/[c] act on it, and writing it
    # back would revert a post the cron just published, drop the
    # announcement URL it stored, and (via [s]) announce it a second time.
    # Same hazard edit_post guards against, same guard.
    original_raw = File.read(path, encoding: 'utf-8')
    post = JSON.parse(original_raw)
    year = File.basename(File.dirname(path))

    lines = props_frame_lines(post, path, slug, year)
    prompt = props_prompt(post, path, slug, network_label)

    if screen
      keys = Tui.fold_prompt(Tui.paint(prompt, :dim), Tui.term_width).lines.map(&:chomp)
      screen.paint(props_fold(lines, Tui.term_width) + keys, keep_last: keys.size)
      key = screen.key
      next if key == :resize

      # The frame's key comes back as a symbol for Enter and Esc, where the
      # line-based dialog has always produced an empty string; the case
      # statements below were written against that and stay untouched.
      key = '' unless key.is_a?(String)
    else
      puts
      lines.each { |line| puts line }
      key = Tui.key_choice(prompt)
      # A pipe echoes nothing back, so the prompt's own row is still open --
      # closed here, before an action prints under it. Without it every
      # answer this dialog gives landed ON the keys: "[Enter] zpět: Datum
      # publikace…". The frame's row is closed on the way out instead (see
      # props_close), because there the frame is what stays on screen.
      puts
    end

    if draft?(post)
      case key
      when 'p'
        # Asked, as this screen's "guarded actions" promise: one keystroke
        # published the post, deployed the site and -- on a site with a
        # network -- announced it, which nothing takes back. Esc is no.
        published = false
        props_run(screen) do
          published = props_confirm_publish(post, network_label)
          published ? publish_draft(slug) : :nothing
        end
        return if published
      when 's'
        props_run(screen) do
          puts
          prompt_and_schedule(path, post, raw: original_raw)
        end
      when 'n'
        unless post['scheduled']
          props_run(screen) { puts props_unknown(prompt) }
          next
        end
        props_run(screen) { unschedule_post(path, post, slug, raw: original_raw) }
      when 'r'
        slug = props_run(screen) { rename_post(path, post, raw: original_raw) }
      when 'e'
        props_run(screen) { props_properties(path, slug, raw: original_raw) }
      when 'v'
        props_run(screen) { props_versions(path, slug) }
      when 'q'
        props_run(screen) { props_qr_available?(post) ? props_show_qr(post) : puts(props_unknown(prompt)) }
      when 'x'
        # Same shape as the [x] branch of draft_decision_loop: a deleted
        # draft only changes the preview, so the rebuild needs no asking.
        gone = props_run(screen) do
          delete_post(slug) && rebuild_and_deploy(t('cli.updating_preview'))
        end
        next unless gone

        return
      when '' then return props_close(screen)
      else props_run(screen) { puts props_unknown(prompt) }
      end
    else
      case key
      when 'u'
        props_run(screen) { cmd_unpublish(slug) }
        # A cancelled confirmation leaves the post published -- come back
        # to the dialog rather than ending it. After a real unpublish the
        # draft decision loop has already offered everything there is.
        p2 = find_post_path(slug)
        return if p2.nil? || draft?(JSON.parse(File.read(p2, encoding: 'utf-8')))
      when 't'
        unless network_label
          props_run(screen) { puts props_unknown(prompt) }
          next
        end
        props_run(screen) do
          puts
          network == :bluesky ? cmd_bluesky(slug) : cmd_toot(slug)
        end
      when 'c'
        props_run(screen) { toggle_pin(path, post, slug, raw: original_raw) }
      when 'r'
        slug = props_run(screen) { rename_post(path, post, raw: original_raw) }
      when 'a'
        props_run(screen) { props_addresses(path, slug) }
      when 'e'
        props_run(screen) { props_properties(path, slug, raw: original_raw) }
      when 'v'
        props_run(screen) { props_versions(path, slug) }
      when 'x'
        props_run(screen) { cmd_delete(slug) }
        # Gone -> leave. Still here -> the delete was cancelled, so stay.
        # Asked about THIS file, not about the slug: with the same slug in
        # two years, "does a post by this name still exist?" is answered by
        # the OTHER one, and the dialog quietly redrew itself around a post
        # nobody had opened -- same keys, different post, one keystroke
        # from deleting that one too.
        return unless File.exist?(path)
      when '' then return props_close(screen)
      else props_run(screen) { puts props_unknown(prompt) }
      end
    end
  end
end

# The pin is the one boolean attribute, and flipping a boolean through a
# whole editor session was exactly the friction the dialog exists to
# remove -- so after its first real use it graduated to an action. The
# header still carries `pinned:` and still works; this is the short way.
# Unpinning deletes the key rather than writing false, so an unpinned
# post looks like every other unpinned post.
def toggle_pin(path, post, slug, raw: nil)
  abort_if_post_changed(path, raw, slug) if raw
  if truthy_frontmatter?(post['pinned'])
    updated = post.dup
    updated.delete('pinned')
    AtomicWrite.write_json(path, updated)
    puts Tui.paint(t('cli.pin_off', slug: slug), :green)
  else
    # Only one pin ever shows (the build takes the newest and warns), so
    # a second one deserves a heads-up naming the first -- not a refusal:
    # pinning the newer post is almost always the intent, and unpinning
    # the other one is one [c] away.
    other = load_posts_summary.find { |p| p[:pinned] && p[:slug] != slug }
    AtomicWrite.write_json(path, post.merge('pinned' => true))
    puts Tui.paint(t('cli.pin_on', slug: slug), :green)
    puts t('cli.pin_other', slug: other[:slug]) if other
  end
  maybe_rebuild
end

# Renaming is an ACTION with a guard, not an attribute: a published slug
# is a public address, so the old one has to keep answering. The post
# records every address it ever had (former_slugs, as "year/slug" frozen
# at rename time), and the build turns each into a one-page redirect stub
# -- the cost of a rename is one extra page, not a broken link. A draft
# has no public address yet, so its rename records nothing; only its
# preview URL changes, which is why that path redeploys the preview.
#
# The addresses a post used to answer at, and the one way to drop one.
#
# A former_slugs entry normally needs no attention: it is a redirect, it
# costs one stub page, and it keeps an old link alive. But an entry can go
# stale -- a NEW post takes that address, the build refuses to overwrite a
# live page with a stub (rightly) and says so on every single build. That
# warning had no cure: nothing in the CLI could remove the entry, and the
# only remaining option was hand-editing the post's JSON, which is exactly
# what this dialog exists to avoid.
#
# Taken addresses are marked as such, because that is the whole reason
# someone would come here: the marked one is the entry to drop.
# The [v] key joins the prompt only for a post that has something to show.
# A row of actions is read every time the dialog opens, and one that is
# there on every post from the day it is installed -- doing nothing on all
# of them until somebody has edited one -- costs more attention than it
# saves. Inserted before [Enter], which is literal in every locale.
def with_versions_key(prompt, path, slug)
  year = File.basename(File.dirname(path))
  return prompt if PostVersions.list(slug, year, content_dir: CONTENT_DIR).empty?

  prompt.sub('[Enter]') { "#{t('cli.props_action_versions')}[Enter]" }
end

def version_row(file, index)
  format('%2d.  %s', index + 1, PostVersions.human_stamp(File.basename(file, '.json')))
end

# What the version SAYS, for the line under the cursor. A stamp answers
# "when", and until now that was the whole of it -- restoring meant picking
# by time and hoping, on the one screen where the point is to recognise a
# text you wrote. Title first because that is what a post is filed under
# here; failing that the opening words, which is what an untitled post is
# recognised by.
#
# Read on demand, for the selected row only: ten versions of a long post
# are ten files nobody needs opened to walk past them.
def version_preview(file)
  post = JSON.parse(File.read(file, encoding: 'utf-8'))
  title = post['title'].to_s.strip
  return title unless title.empty?

  text = Array(post['content']).filter_map { |b| b['text'] if b['type'] == 'text' }.join(' ')
  text.strip.gsub(/\s+/, ' ')
rescue StandardError
  # A version that will not parse is exactly the one somebody may be trying
  # to restore FROM, so it stays in the list, just without a preview.
  nil
end

# Same two faces as every other picker here: arrow keys in a terminal, a
# numbered list and a read line when piped. This screen was the one place
# that asked for a number even in a terminal, which made it the only list
# in the wizard a cursor could not walk.
#
# Unlike the other pickers it still says so when the number is out of range
# instead of quietly going back: a piped caller that typed 9 for three
# versions has made a mistake worth hearing about, and the sentence for it
# already exists in every locale.
def version_pick(rows, header, versions)
  if Tui.interactive?
    return Tui.menu(rows, header: header, hint: t('cli.versions_menu_hint'),
                          context: ->(i) { version_preview(versions[i]) })
  end


  header.each { |line| puts line }
  rows.each { |row| puts "  #{row}" }
  puts
  print t('cli.versions_prompt', count: rows.size)
  line = $stdin.gets.to_s.strip
  # A pipe echoes nothing, so the prompt's own row is still open -- closed
  # here, exactly as address_pick and queue_pick close theirs. Every caller
  # then writes the blank line after the picker itself.
  puts
  return nil if line.empty?

  index = line.to_i - 1
  return index if line =~ /\A\d+\z/ && (0...rows.size).cover?(index)

  puts t('cli.versions_unknown')
  nil
end

# The undo for editing. Lists what this post said before its recent saves
# and puts one of them back -- keeping the current text as a version of its
# own first, so choosing wrong is itself undoable.
#
# Only the text comes back. Media is not versioned (see lib/post_versions.rb),
# so a version old enough to name an image the post no longer has would
# restore a broken reference -- which is what the cap on how many are kept
# is for, and what the sentence under the list says out loud.
# The properties a post carries that are not its text: the series it
# belongs to, what it is tagged with, what kind of post it is, and the
# three flags that decide where it shows up. Every one of them used to
# need `edit` -- the whole article open in an editor to change one word
# about it -- and since the link card arrived, editing a post whose
# blocks markdown cannot all write down asks whether it may drop them.
# Changing a property should not cost the text.
#
# One rebuild at the end rather than one per change: setting a series and
# a type is two answers to one question, and on a large archive each
# rebuild is the better part of a minute.
def props_properties(path, slug, raw: nil)
  changed = false
  loop do
    post = JSON.parse(File.read(path, encoding: 'utf-8'))
    rows = property_rows(post)
    index = properties_pick(rows.map { |r| r[:row] },
                            [t('cli.properties_heading', slug: slug), ''],
                            t('cli.properties_hint'))
    puts
    break if index.nil? || rows[index].nil?

    updated = rows[index][:set].call(post)
    next if updated.nil?

    # The same guard every other write in this dialog takes, and for the
    # same reason: the screen can sit here for minutes while the
    # scheduled-publish cron runs every fifteen.
    abort_if_post_changed(path, raw, slug) if raw
    AtomicWrite.write_json(path, updated)
    raw = File.read(path, encoding: 'utf-8')
    changed = true
    puts t('cli.property_saved')
    puts
  end
  maybe_rebuild if changed
end

# What the screen offers, and what each row does when it is chosen. The
# value is shown the way the frame above shows it, so the same word means
# the same thing in both places.
def property_rows(post)
  hero = post.key?('hero') ? truthy_frontmatter?(post['hero']) : nil
  toc = post['toc'].nil? ? nil : truthy_frontmatter?(post['toc'])
  [
    { row: t('cli.property_series', value: property_value(post['series'])),
      set: ->(p) { ask_series(p) } },
    { row: t('cli.property_series_part', value: property_value(post['series_part'])),
      set: ->(p) { ask_series_part(p) } },
    { row: t('cli.property_tags', value: property_value((post['tags'] || []).join(', '))),
      set: ->(p) { ask_tags(p) } },
    { row: t('cli.property_type', value: post['type'].to_s.empty? ?
                                         t('cli.property_type_derived', type: ContentType.dominant(post)) :
                                         post['type'].to_s),
      set: ->(p) { ask_type(p) } },
    { row: t('cli.property_unlisted', value: t(Publishing.unlisted?(post) ? 'cli.property_yes' : 'cli.property_no')),
      set: ->(p) { toggle_flag(p, 'unlisted', two_state: true) } },
    { row: t('cli.property_hero', value: property_flag(hero)),
      set: ->(p) { toggle_flag(p, 'hero') } },
    { row: t('cli.property_toc', value: property_flag(toc)),
      set: ->(p) { toggle_flag(p, 'toc') } }
  ]
end

def property_value(value)
  value.to_s.strip.empty? ? t('cli.property_none') : value.to_s
end

# Three states, not two: a post that says nothing about hero or toc takes
# the site's answer, and that is a different thing from saying no. The
# screen says which of the three it is rather than showing a checkbox
# that cannot tell them apart.
def property_flag(value)
  return t('cli.property_default') if value.nil?

  t(value ? 'cli.property_yes' : 'cli.property_no')
end

# Both faces, like every other picker in this dialog: a frame where there
# is a terminal, a numbered list where the answer comes down a pipe.
def properties_pick(rows, header, hint)
  return Tui.menu(rows, header: header, hint: hint) if Tui.interactive?

  header.each { |line| puts line }
  rows.each_with_index { |row, i| puts format('  %<n>d) %<row>s', n: i + 1, row: row) }
  puts
  print t('cli.properties_prompt', count: rows.size)
  line = $stdin.gets.to_s.strip
  puts
  return nil if line.empty?

  index = line.to_i - 1
  index.between?(0, rows.size - 1) ? index : nil
end

# The series the site already has, with how many posts carry each -- so
# the answer is usually a keystroke and not a spelling. `check` reports
# two series that differ by a letter; this is where that stops happening.
def ask_series(post)
  known = load_posts_summary.filter_map { |p| p[:series].to_s.strip }
                            .reject(&:empty?).tally
                            .sort_by { |name, count| [-count, name.downcase] }
  rows = [t('cli.series_none_row')] +
         known.map { |name, count| t('cli.series_row', name: name, count: count) } +
         [t('cli.series_new_row')]
  index = properties_pick(rows, [t('cli.series_heading'), ''], t('cli.properties_hint'))
  return nil if index.nil?

  if index.zero?
    # The part number goes with it: a number without a series is a field
    # nothing reads, and leaving it behind is how a post rejoins a series
    # later carrying a position from another one.
    updated = post.dup
    updated.delete('series')
    updated.delete('series_part')
    return updated
  end
  return post.merge('series' => known[index - 1].first) unless index == rows.size - 1

  print t('cli.series_prompt')
  name = $stdin.gets&.strip.to_s
  puts unless Tui.interactive?
  name.empty? ? nil : post.merge('series' => name)
end

def ask_series_part(post)
  if post['series'].to_s.strip.empty?
    puts t('cli.series_part_needs_series')
    puts
    return nil
  end

  print t('cli.series_part_prompt')
  answer = $stdin.gets&.strip.to_s
  puts unless Tui.interactive?
  return nil if answer.empty?

  # A dash clears it, the way the series row's first entry clears the
  # series: without one there is no way back to "ordered by date".
  updated = post.dup
  if answer == '-'
    updated.delete('series_part')
    return updated
  end
  # Digits, and not one that starts at zero: a part number is a POSITION
  # and a series has no position nought. The build has to do something
  # with a 0 -- it clamps it to the front -- so this screen would have
  # gone on saying "part 0" about a post every page of the site calls
  # part 1. An answer this cannot use changes nothing and leaves the row
  # showing what the post still carries, the way the rest of the screen
  # answers one.
  return nil unless answer.match?(/\A[1-9]\d{0,3}\z/)

  updated.merge('series_part' => answer.to_i)
end

# The tags, as one line -- which is how they are written everywhere else
# in this engine, and what somebody fixing a typo expects to be handed.
# The site's own most-used tags are printed above it, because the mistake
# this screen exists to prevent is a second spelling of a tag that is
# already there.
def ask_tags(post)
  known = load_posts_summary.flat_map { |p| p[:tags] }.map(&:to_s).reject(&:empty?)
                            .tally.sort_by { |name, count| [-count, name.downcase] }
  puts t('cli.tags_current', tags: property_value((post['tags'] || []).join(', ')))
  puts t('cli.tags_known', tags: known.first(15).map(&:first).join(', ')) if known.any?
  print t('cli.tags_prompt')
  answer = $stdin.gets&.strip.to_s
  puts unless Tui.interactive?
  return nil if answer.empty?

  return post.merge('tags' => []) if answer == '-'

  # Read exactly as the front matter reads them, so a tag typed here and
  # a tag typed there are the same tag: split on commas, the hash and the
  # brackets stripped, empties dropped.
  tags = tags_from_frontmatter(answer)
  tags.empty? ? nil : post.merge('tags' => tags)
end

# The eight the engine knows, plus the way back to letting the content
# decide. A post with no `type` of its own is not typeless -- it is
# whatever its blocks make it -- so that row says which type that is.
def ask_type(post)
  types = ContentType::PRIORITY
  rows = [t('cli.type_derived_row', type: ContentType.dominant(post.merge('type' => nil)))] +
         types.map { |name| t('cli.type_row', type: name) }
  index = properties_pick(rows, [t('cli.type_heading'), ''], t('cli.properties_hint'))
  return nil if index.nil?

  updated = post.dup
  if index.zero?
    updated.delete('type')
    return updated
  end
  updated.merge('type' => types[index - 1])
end

# unlisted is a yes or a no; hero and toc have a third state -- the
# site's own answer -- and it has to be reachable, or turning one off
# here would be a decision nobody can undo from this screen.
def toggle_flag(post, key, two_state: false)
  updated = post.dup
  current = post.key?(key) ? truthy_frontmatter?(post[key]) : nil
  if two_state
    current ? updated.delete(key) : updated[key] = true
    return updated
  end

  case current
  when nil then updated[key] = true
  when true then updated[key] = false
  else updated.delete(key)
  end
  updated
end

def props_versions(path, slug)
  year = File.basename(File.dirname(path))
  versions = PostVersions.list(slug, year, content_dir: CONTENT_DIR)
  if versions.empty?
    puts t('cli.versions_none')
    puts
    return
  end

  # Both lines travel INTO the picker's frame. Printed here, as they were
  # while the menu repainted in place, the frame would paint over them --
  # and what it painted over was the heading naming the post and the
  # warning that images are not versioned, which is the one thing a reader
  # has to weigh before choosing. The warning sits above the list on
  # purpose: it is about the whole operation, and a warning is worth more
  # read before the choosing than after it.
  header = [t('cli.versions_heading', slug: slug), t('cli.versions_media_note'), '']
  index = version_pick(versions.map.with_index { |file, i| version_row(file, i) }, header, versions)
  # The blank line after the picker, written here rather than in either of
  # its two faces: Tui.menu only closes the row its frame left open. Without
  # it the confirmation below stood on the row immediately under the keys.
  puts
  return if index.nil?

  chosen = versions[index]
  restored = begin
    JSON.parse(File.read(chosen, encoding: 'utf-8'))
  rescue JSON::ParserError, SystemCallError => e
    # A version is a file like any other -- a half-written save, a copy the
    # cloud is still bringing down. Ending the whole CLI in a parser error
    # was the one thing this screen must not do: it is where somebody goes
    # precisely BECAUSE something is wrong.
    puts Tui.paint("⚠️  #{File.basename(chosen)}: #{e.class} -- #{e.message.lines.first.to_s.strip[0, 80]}", :yellow)
    puts
    next_round = true
    nil
  end
  return props_versions(path, slug) if restored.nil? && next_round
  # One key, not a typed word. This engine keeps typing for what DISAPPEARS
  # -- deleting a post and unpublishing one both ask for the slug -- and
  # restoring a version loses nothing: the current text is kept as a version
  # of its own first, which is what the sentence above the prompt says. A
  # confirmation that explains the move is reversible and then asks you to
  # write something out argues with itself. It stays a confirmation rather
  # than becoming none, because Enter in the list is a single keystroke and
  # this overwrites the text being worked on.
  unless Tui.yes?(Tui.key_choice(t('cli.versions_confirm')))
    # No blank line of its own: cli.cancelled_nothing_saved ends in one
    # already, which is how its other two callers (both aborts) get theirs.
    # With this puts as well, cancelling a restore was the one place in the
    # wizard that left two.
    puts t('cli.cancelled_nothing_saved')
    return
  end

  restore_version(path, restored)
  puts t('cli.versions_restored', path: path)
  puts
  rebuild_and_deploy(t('cli.updating_preview'))
end

# The restore itself, shared with `props --restore-version --json`.
def restore_version(path, restored)
  # The current text becomes a version too, so this is not the one move in
  # the engine that cannot be walked back.
  PostVersions.keep(path, content_dir: CONTENT_DIR)
  current = JSON.parse(File.read(path, encoding: 'utf-8'))
  # Held before the loop below replaces it: these blocks carry the only
  # record of where each media file was downloaded from.
  live_content = current['content']
  # Only what the author writes comes back. Everything the engine owns --
  # the announcement URLs, the draft token, the state, the redirects --
  # belongs to the post as it is NOW, and restoring an old copy of it would
  # sever a live thread or resurrect an address that has since been spent.
  %w[title tags content type hero].each do |key|
    restored.key?(key) ? current[key] = restored[key] : current.delete(key)
  end
  # ...and the words of every language the version has. Its WORDS: the
  # address a language serves the post at and the old addresses it is
  # owed stay as they are now, for the reason the redirects above do. A
  # language the post has lost since comes back whole, as the version
  # held it; one the version never had is left alone -- a restore puts
  # words back, it does not take a language away.
  if restored['translations'].is_a?(Hash)
    languages = current['translations'].is_a?(Hash) ? current['translations'].dup : {}
    restored['translations'].each do |lang, was|
      next unless was.is_a?(Hash)

      now = languages[lang].is_a?(Hash) ? languages[lang].dup : was.dup
      Translations::TEXT_KEYS.each { |key| was.key?(key) ? now[key] = was[key] : now.delete(key) }
      languages[lang] = now
    end
    current['translations'] = languages unless languages.empty?
  end
  # `src` is engine-side too, and older than this dialog knows: every
  # version written before media entries started carrying the address the
  # file came from -- which is every version in every archive that predates
  # it, i.e. the whole of any installation being upgraded -- restores a
  # content array with the key simply missing. The post then cannot say
  # which of the archive's files it already holds, and the next import
  # fetches every one of them again. Taken from the copy being replaced,
  # exactly as edit_post takes it from the stored post.
  restore_media_src(current['content'], live_content)
  AtomicWrite.write_json(path, current)
end

def props_addresses(path, slug)
  loop do
    # Re-read at the top of every pass rather than trusting the copy the
    # dialog is holding: this screen writes the post back, and the window
    # between reading it and writing it is however long someone spends at
    # the picker -- with the scheduled-publish cron running every 15
    # minutes. The write below refuses if anything moved in between.
    raw = File.read(path, encoding: 'utf-8')
    post = JSON.parse(raw)
    entries = address_entries(post)
    if entries.empty?
      puts t('cli.addresses_none')
      puts
      return
    end

    # The post's own address today, in the shape its kind of address is
    # written in -- a page's has no year in it. Compared against, so the
    # row for "the address I am at right now" is not marked as taken by
    # somebody else.
    current = PostAddress.vacated_marker(post, slug: slug)
    rows = entries.each_with_index.map do |(key, value), i|
      lang = address_language(key)
      lang ? "#{address_row(value, current, i)}  [#{lang}]" : address_row(value, current, i)
    end
    # Into the frame, not above it -- see version_pick.
    index = address_pick(rows, [Tui.paint(t('cli.addresses_heading', count: entries.size), :dim), ''])
    # The blank line after a picker is the caller's to write -- Tui.menu
    # only closes the row its frame left open. Cancelling out of the list
    # said nothing at all, so the wizard's "press a key" sat directly under
    # the keys; the confirmation below had the same row to itself.
    puts
    return if index.nil?

    key, former = entries[index]
    print t('cli.addresses_drop_confirm', address: former)
    next unless Tui.yes?(Tui.key_choice(''))

    abort_if_post_changed(path, raw, slug)
    AtomicWrite.write_json(path, without_address(post, key, former))
    puts Tui.paint(t('cli.addresses_dropped', address: former), :green)
    maybe_rebuild
  end
end

# "2019/old-title  — taken by another post" for the stale ones. Taken
# means: a post other than this one owns that year/slug today, so the
# build will never emit the stub and the warning repeats forever.
#
# The comparison is against the post's whole current address, not its
# slug: a post that moved between years keeps its slug, and the address it
# vacated is precisely the one another post can take.
# Both lists, in one list. A post records the addresses it has left in
# former_slugs ("year/slug"); a PAGE records them in redirect_from
# ("/slug/"), because a page's address has no year to write down. The
# dialog read only the first, so a renamed page was told it had no old
# addresses at all -- while the build warned about the one it could not
# place, on every single run, with nothing anywhere able to clear it.
#
# ...and a third: the old addresses of the post's text in ANOTHER language
# (translations.<lang>.former_slugs), which the build serves and `check`
# asks about like the other two. They were in neither this list nor any
# command -- so `check` could say "take the entry out" about an address
# this screen said the post did not have, and the only way to do it was
# a text editor in the post's JSON.
def address_entries(post)
  Array(post['former_slugs']).map { |value| ['former_slugs', value.to_s] } +
    Array(post['redirect_from']).map { |value| ['redirect_from', value.to_s] } +
    Translations.former_slugs(post).map { |lang, value| ["translations.#{lang}.former_slugs", value.to_s] }
end

# The language an entry of address_entries belongs to, or nil for the
# post's own two lists.
def address_language(key)
  key[/\Atranslations\.(.+)\.former_slugs\z/, 1]
end

# The post without one of its old addresses, wherever address_entries
# found it. A list left empty is taken off, as it always was; the
# translation it belonged to stays.
def without_address(post, key, former)
  updated = JSON.parse(JSON.generate(post))
  lang = address_language(key)
  holder = lang ? updated['translations'][lang] : updated
  list = lang ? Translations::FORMER_KEY : key
  remaining = Array(holder[list]).map(&:to_s) - [former]
  remaining.empty? ? holder.delete(list) : holder[list] = remaining
  updated
end

# Who is standing at a root address today: a page of that slug, whatever
# year its file sits in. Same question address_occupant answers for a
# post's address, asked the way a page is served.
def root_occupant(name)
  PathGlob.under(CONTENT_DIR, '*', "#{PathGlob.literal(name)}.json").sort.each do |file|
    candidate = begin
      JSON.parse(File.read(file, encoding: 'utf-8'))
    rescue StandardError
      next
    end
    next unless candidate.is_a?(Hash) && PostAddress.page?(candidate)

    return draft?(candidate) ? :draft : :published
  end
  nil
end

def address_row(former, current, index)
  parts = former.split('/').reject(&:empty?)
  page_address = former.start_with?('/')
  occupant = if former == current
               nil
             elsif page_address && parts.size == 1
               root_occupant(parts.first)
             elsif parts.size == 2
               address_occupant(parts)
             end
  note = if !page_address && parts.size != 2
           "  #{t('cli.addresses_unusable')}"
         elsif occupant == :draft
           "  #{t('cli.addresses_taken_draft')}"
         elsif occupant
           "  #{t('cli.addresses_taken')}"
         else
           ''
         end
  format('%2d.  %s%s', index + 1, former, note)
end

# Which kind of post owns year/slug today; nil when nobody does. The kind
# matters: a draft emits no page, so the build still writes the redirect
# stub there and the old link keeps working -- the takeover only happens
# when that draft publishes. Told "this redirect never happens", the
# owner's next move is dropping an address that is doing its job.
def address_occupant(parts)
  year, slug = parts
  # The file may sit in any year's folder: what decides the address is the
  # DATE. Reading only <year>/<slug>.json answered about a file rather than
  # about an address, which is the same narrow question the six writing
  # paths were asking until this release.
  PathGlob.under(CONTENT_DIR, '*', "#{PathGlob.literal(slug)}.json").sort.each do |file|
    candidate = begin
      JSON.parse(File.read(file, encoding: 'utf-8'))
    rescue StandardError
      next
    end
    next unless candidate.is_a?(Hash) && !PostAddress.page?(candidate)
    next unless PostAddress.date_year(candidate) == year

    return draft?(candidate) ? :draft : :published
  end
  nil
rescue Errno::ENOENT
  nil
rescue StandardError
  # An occupant that will not read or parse still owns the path --
  # promising a live redirect on its account would be a guess.
  :published
end

# Same two faces as every other picker here: arrow keys in a terminal, a
# numbered list and a read line when piped.
def address_pick(rows, header)
  return Tui.menu(rows, header: header, hint: t('cli.addresses_menu_hint')) if Tui.interactive?

  puts
  header.each { |line| puts line }
  rows.each { |row| puts "  #{row}" }
  puts
  print t('cli.addresses_pick_prompt')
  line = $stdin.gets&.strip.to_s
  puts
  index = line.to_i - 1
  line =~ /\A\d+\z/ && (0...rows.size).cover?(index) ? index : nil
end

# Returns the slug the caller should continue with: the new one after a
# rename, the old one after any kind of cancel.
def rename_post(path, post, raw: nil)
  old_slug = post['slug']

  puts
  print t('cli.rename_prompt')
  input = $stdin.gets&.strip.to_s
  # A terminal echoes the Enter and closes the prompt's row; a pipe echoes
  # nothing, so without this every answer below was printed onto the prompt
  # itself -- "Přejmenovat na: Zrušeno." The same line Wizard.ask writes for
  # the same reason.
  puts unless Tui.interactive?
  # Each of the ways out below ends with one blank line, like every other
  # command reachable from the wizard: this one is run from the properties
  # dialog through screen.leave, and without it the "press a key" that
  # follows sat flush against whatever was just refused.
  if input.empty?
    puts t('cli.cancelled')
    puts
    return old_slug
  end

  new_slug, problem = rename_check(post, path, input)
  if problem
    puts problem.last
    puts
    return old_slug
  end

  if draft?(post)
    puts t('cli.rename_confirm_draft', old: old_slug, new: new_slug)
  else
    # The addresses the site actually answers at: a page has no year in
    # its address, and a post whose date was corrected across a year lives
    # under the DATE's year, not the folder's. The banner two rows above
    # this dialog had it right while the promise below did not.
    page = PostAddress.page?(post)
    address_year = PostAddress.date_year(post)
    puts t('cli.rename_confirm',
           old_url: published_url(old_slug, address_year, page: page),
           new_url: published_url(new_slug, address_year, page: page))
  end
  unless Tui.yes?(Tui.key_choice(t('cli.rename_go')))
    puts t('cli.cancelled')
    puts
    return old_slug
  end

  # After the confirmation, before the first move. A capture written back
  # here is worse than elsewhere: `draft?(post)` reads the STALE state, so
  # a post the cron published two prompts ago is renamed as if it were a
  # draft -- no former_slugs, and the address it has been live at since
  # then dies with no redirect.
  abort_if_post_changed(path, raw, old_slug) if raw
  rename_apply(path, post, new_slug)

  puts Tui.paint(t('cli.renamed_label', slug: new_slug), :green)
  if draft?(post)
    rebuild_and_deploy(t('cli.updating_preview'))
  else
    maybe_rebuild
  end
  new_slug
end

# What the typed name becomes, or why it cannot: [new_slug, nil] or
# [nil, [code, sentence]]. Shared with `props --rename --json`, so the
# dialog and the program refuse exactly the same names.
def rename_check(post, path, input)
  old_slug = post['slug']
  year = File.basename(File.dirname(path))

  new_slug = Slug.slugify(input)
  return [nil, ['rename_unusable', t('cli.rename_unusable', input: input)]] if new_slug.empty?
  # A slug is a filename (<slug>.json) and a URL segment; slugify keeps it
  # to safe characters but not to a safe length, so a pasted paragraph
  # reaches the write as a filename the filesystem rejects with a raw
  # ENAMETOOLONG. cmd_add caps its slug at eight words for readability;
  # this caps by bytes for correctness, well under any filesystem's limit.
  return [nil, ['rename_too_long', t('cli.rename_too_long')]] if new_slug.bytesize > 200
  return [nil, ['rename_same', t('cli.rename_same')]] if new_slug == old_slug

  # Same guard as edit and publish, and it has to refuse EXACTLY what the
  # build refuses -- so it asks PostAddress the same question the build
  # asks, instead of working out its own answer. Comparing served
  # addresses was its own answer, and it let through both pairs the build
  # stops on: a draft (served under its token, but its file and media sit
  # under year/slug like everyone else's) and a page (served at the root,
  # so its year never seemed to matter). Either one turned a rename into a
  # site that would not build.
  new_path = File.join(CONTENT_DIR, year, "#{new_slug}.json")
  new_media_dir = File.join(MEDIA_DIR, year, new_slug)
  taken_address = AddressGuard.occupant(post, content_dir: CONTENT_DIR, slug: new_slug,
                                        path: new_path)
  if File.exist?(new_path) || Dir.exist?(new_media_dir) || taken_address || (years_holding(new_slug) - [year]).any?
    # Not the shared post_already_exists text: that one says "continuing
    # would overwrite it -- resolve manually", and a refused rename
    # neither continues nor needs resolving. Picking another slug does.
    #
    # An occupant nobody can read is refused just the same -- a place whose
    # owner will not open is not free space -- but it gets its own sentence,
    # because "another post already uses that slug" is a claim about a file
    # this process never managed to look at, and the reader would go
    # looking for a post that may not be there.
    if taken_address && AddressGuard.unreadable?(taken_address)
      return [nil, ['rename_unreadable', t('cli.rename_unreadable', slug: new_slug, path: taken_address)]]
    end

    return [nil, ['rename_taken', t('cli.rename_taken', slug: new_slug)]]
  end
  [new_slug, nil]
end

# The rename itself. Returns the post's new path.
def rename_apply(path, post, new_slug)
  old_slug = post['slug']
  year = File.basename(File.dirname(path))
  new_path = File.join(CONTENT_DIR, year, "#{new_slug}.json")
  new_media_dir = File.join(MEDIA_DIR, year, new_slug)

  updated = post.merge('slug' => new_slug)
  unless draft?(post)
    # The year the post was SERVED under -- its date's, not its folder's.
    # Those two part company after a date is corrected across a year, and
    # recording the folder's year left the live address dying without a
    # redirect while a stub appeared at an address nobody ever linked to.
    # One rule for the address being vacated, and one for where the debt is
    # written down -- see lib/post_address.rb. A rename back to an earlier
    # slug must not leave that address redirecting to itself, which is what
    # spend_vacated takes care of.
    PostAddress.spend_vacated(updated, PostAddress.vacated_marker(post, slug: old_slug), slug: new_slug)
  end

  # Media first, replacement JSON second, old JSON last -- the same order
  # edit_post uses, for the same reason: no step may remove the only copy
  # of anything before its replacement exists.
  PostWriter.move_media_dir(File.join(MEDIA_DIR, year, old_slug), new_media_dir)
  # The edit history is keyed by year/slug like the media, so it renames
  # with the post -- the trash has always taken it along (delete and
  # restore both do). Left under the old slug, the [v] dialog went dark
  # and the orphaned directory waited to be inherited by a future post
  # born under that name.
  PostVersions.move(old_slug, year, from_content_dir: CONTENT_DIR,
                    to_dir: File.join(PostVersions.versions_root(CONTENT_DIR), year, new_slug))
  AtomicWrite.write_json(new_path, updated)
  File.delete(path)
  Publishing.move_announcement(path, new_path)
  new_path
end

# Which languages the site publishes that this post has no words in.
#
# Empty on a site that names no `site.locales` -- every site today -- so
# nothing below it ever asks such a site anything.
def missing_translations(post)
  own = SiteConfig.get('site', 'lang', default: 'en').to_s
  named = Array(SiteConfig.get('site', 'locales', default: nil)).map { |code| code.to_s.strip }.reject(&:empty?)
  return [] if named.empty?

  (named - [own]) - Translations.languages(post)
end

# The site's own answer to the question below, given once: it publishes a
# post in the languages the post has. `publishing.allow_partial: true` in
# config/site.yml is `--allow-partial` said for every post -- for the site
# where a translation is the exception. Such a site was asked at every
# publish what it had long decided, and its phone could not answer at
# all: a file sent with `publish: yes` stayed a draft every time.
#
# Only `true` says it. Left out, false, or a word in quotes, the question
# stays where it was; doctor names a value that is neither true nor false.
def partial_allowed?
  SiteConfig.get('publishing', 'allow_partial', default: false) == true
end

# Every language the site publishes except the one it is written in --
# the languages a post can be translated INTO. Empty on a site that names
# no `site.locales`, which is what keeps every screen below unchanged for
# the sites that publish one language.
def other_languages
  own = SiteConfig.get('site', 'lang', default: 'en').to_s
  named = Array(SiteConfig.get('site', 'locales', default: nil)).map { |code| code.to_s.strip }
  (named.reject(&:empty?) - [own]).uniq
end

# The [t] of the draft dialog (#66): naming the language where there is
# one to translate into, asking which where there are several, and
# nothing at all on a site in one language, whose dialog stays as it was.
def translate_offer(langs)
  return '' if langs.empty?
  return t('cli.what_next_translate_one', lang: language_name(langs.first)) if langs.size == 1

  t('cli.what_next_translate')
end

# Which language [t] translates into, on a site with several: a key per
# language, in the order the site names them. Anything else is back.
def pick_translation_language(langs)
  choices = langs.each_with_index.map { |code, i| "[#{i + 1}] #{language_name(code)}" }.join('  ')
  key = Tui.key_choice(t('cli.translate_which', choices: choices))
  index = key.to_s =~ /\A[1-9]\z/ ? key.to_i - 1 : nil
  index && langs[index]
end

# A language's name in its own language, which is the only name somebody
# looking for it recognises -- and the code itself when the engine has no
# file for it, rather than a blank where a name should be.
#
# The site's own word for it first, as the build reads it (`language_name`
# in config/site.<code>.yml): a language with a borrowed interface has no
# other, and was "sk" in every picker.
def language_name(code)
  said = SiteConfig.language_data(code.to_s)['language_name']
  return said.strip if said.is_a?(String) && !said.strip.empty?
  return code.to_s unless I18n.locale_file?(code.to_s)

  name = I18n.load_locale(code.to_s)['language_name'].to_s
  name.empty? ? code.to_s : name
end

# What a post has in a language: words, a title somebody started and left,
# or nothing. The same three states `check --languages` prints, worked out
# the same way -- a language counts when it has a BODY.
def language_state(post, lang)
  entry = post['translations'].is_a?(Hash) ? post['translations'][lang.to_s] : nil
  return :none unless entry.is_a?(Hash) && entry.slice(*Translations::TEXT_KEYS).compact.any?

  Array(entry['content']).empty? ? :started : :written
end

# The wizard's half of the missing-languages question: write one now,
# publish as it stands, or step back. Answering the first opens the same
# editor `translate` opens and comes back here -- the post is still a
# draft, so nothing has been decided by going there.
#
# true means carry on publishing.
def offer_missing_languages(slug, post)
  return true if partial_allowed?

  missing = missing_translations(post)
  return true if missing.empty?

  # By name, not by code: the person at this prompt is deciding about a
  # language, and `de` is a thing in a config file.
  named = missing.map { |lang| language_name(lang) }.join(', ')
  case Tui.key_choice(t('cli.publish_partial_prompt', langs: named))
  when t('cli.publish_partial_write_key')
    chosen = missing.size == 1 ? missing.first : pick_language_interactively(find_post_path(slug), missing)
    cmd_translate(slug, chosen) if chosen
    false
  when t('cli.publish_partial_anyway_key') then true
  else
    puts t('cli.cancelled')
    puts
    false
  end
end

# Refuses a post the site cannot show in every language it publishes --
# where somebody is watching, and nowhere else.
#
# 🪤 NOT in the cron that publishes the queue: a post there was scheduled
# by a person who already answered this question, and a refusal nobody is
# looking at strands the post in the queue instead of asking anybody.
def refuse_partial!(post, slug, allow_partial, json: false)
  return if allow_partial || partial_allowed?

  missing = missing_translations(post)
  return if missing.empty?

  said = t('cli.publish_partial', slug: slug, langs: missing.join(', '))
  json ? refuse('partial_translation', said) : abort(said)
end

# The post's own words, as lines the editor drops on save. Its title
# rides along in the same shape, because the title is the first thing
# anybody translates and the one the address is made of.
def original_as_notes(post, media_dir)
  # Without the card: the writer drops it anyway (lib/link_card.rb), and
  # the link is not something a translation is asked to write -- it is put
  # back in every language on its own.
  body = MarkdownWriter.blocks_to_markdown(LinkCard.split(post['content']).last, media_dir)
  lines = ["// #{post['title']}", '//'] + body.split("\n", -1).map { |line| line.empty? ? '//' : "// #{line}" }
  "#{lines.join("\n").rstrip}\n"
end

# The address a post will be served at once it is out, in the language
# whose `address_slug` it carries. Drafts live under a token until they are
# published, and comparing tokens answers nothing about collisions.
# The first translated address of `post` that another post already has in
# the same language, as { address:, slug: }, or nil. Asked of the address
# each translation will have when the post is out, the way translate asks.
def translated_address_clash(post)
  langs = Hash(post['translations']).keys
  return nil if langs.empty?

  others = PathGlob.under(CONTENT_DIR, '*', '*.json').filter_map do |file|
    other = begin
      JSON.parse(File.read(file, encoding: 'utf-8'))
    rescue StandardError
      nil
    end
    other if other.is_a?(Hash) && other['slug'].to_s != post['slug'].to_s
  end
  langs.each do |lang|
    mine = Translations.for_lang(post, lang)
    wanted = published_address(mine, mine['address_slug'])
    taken = others.find do |other|
      theirs = Translations.for_lang(other, lang)
      published_address(theirs, theirs['address_slug']) == wanted
    end
    return { address: wanted, slug: taken['slug'] } if taken
  end
  nil
end

def published_address(post, address = nil)
  out = post.reject { |key, _| key == 'draft_token' }.merge('state' => 'published')
  out['address_slug'] = address.to_s unless address.to_s.strip.empty?
  PostAddress.path(out)
end

# Writing a post's other language: the WORDS, and nothing else.
#
# The metadata belong to the post and not to a language (lib/translations.rb)
# -- date, tags, series, state, the pin -- so this editor never shows them.
# The frontmatter here is one line, the title, and everything below it is
# the body. Editing those is `props` and `edit`, in the post's own language,
# and what they change is true in every language at once.
#
# Removing every word saves nothing under that language rather than an
# empty entry: a language a post has no words in must look exactly like a
# language it was never offered in, or the build would give it a page with
# the wrong text in it.
# Whether this site can be asked for `lang` at all: through refuse, so
# `--json` and the file route answer with an object and the terminal with
# its sentence, as everywhere else.
def translate_language!(lang)
  own = SiteConfig.get('site', 'lang', default: 'en').to_s
  offered = ([own] + Array(SiteConfig.get('site', 'locales', default: nil)).map { |c| c.to_s.strip }).uniq.reject(&:empty?)
  refuse('no_locales', t('cli.translate_needs_locales')) if offered.length < 2
  refuse('own_language', t('cli.translate_own_language', lang: lang)) if lang == own
  unless offered.include?(lang)
    refuse('unknown_language', t('cli.translate_unknown_language', lang: lang, known: (offered - [own]).join(', ')))
  end
  own
end

# The translation as the editor opens it: a header of its title and its
# address, then its words -- empty when the language has none yet. The
# address line is shown with what it is, so it can be read as well as
# changed -- and left alone it stays exactly as it was, which is what an
# address is for.
def translation_skeleton(entry, media_dir)
  "---\ntitle: #{entry['title']}\nslug: #{entry['slug']}\n---\n\n" +
    MarkdownWriter.blocks_to_markdown(Array(entry['content']), media_dir)
end

# `translate <slug> --lang xx --json`: what a program needs to write the
# post's text in another language elsewhere -- the translation as it
# stands, the original beside it with its pictures by bare name, and the
# digest `base:` hands back. The text comes back through `add` of a file
# saying `edits:`, `base:` and `lang:` (translation_from_file).
def translate_as_json(slug, lang)
  answer_json { translate_state(slug, lang) }
end

# The post's words in `lang` as a program is handed them (`translate
# --json`), and what `translate --auto --json` starts from.
def translate_state(slug, lang)
  translate_language!(lang)
  path, raw, post = post_for_json(slug)
  year = File.basename(File.dirname(path))
  entry = post.dig('translations', lang)
  entry = {} unless entry.is_a?(Hash)
  media_dir = File.join(MEDIA_DIR, year, slug)
  # Said before the text is handed out, as `drafts --json` and `edit
  # --json` say it of the post's own: a translation holding something
  # its text cannot say is not one to edit from here, and the save
  # would be refused (content_lost).
  lost = unwritable_translation(entry, media_dir)
  problem = if lost.nil?
              'unreadable'
            else
              lost.any? ? 'content_lost' : nil
            end
  { 'ok' => true,
    'post' => { 'slug' => slug, 'year' => year, 'lang' => lang, 'title' => post_name_for(post),
                'written' => Translations.written?(entry),
                'editable' => problem.nil?, 'problem' => problem,
                'text' => translation_skeleton(entry, nil),
                'original' => translation_skeleton({ 'title' => post['title'].to_s, 'slug' => post['slug'],
                                                     'content' => LinkCard.split(post['content']).last }, nil),
                'media' => (Dir.exist?(media_dir) ? Dir.children(media_dir).reject { |f| f.start_with?('.') }.sort : []),
                'preview' => PostAddress.path(post),
                'base' => translation_base(post, lang) },
    'auto' => auto_availability }
end

# What a translation is made from, as `base:` names it: the post's own title
# and text, and what this language has now. Not the whole file: the hash of
# all of it changed when ANOTHER language was saved, or a tag, so the second
# of two translations made side by side was refused as "changed" -- and with
# --auto, made again at a cost. What it must catch it still does: the
# original rewritten, or this language saved from somewhere else meanwhile.
def translation_base(post, lang)
  Digest::SHA256.hexdigest(JSON.generate([post['title'].to_s, post['content'], post.dig('translations', lang)]))
end

# Whether `translate --auto` would run for whoever asks, said before the
# asking: an app shows its button only where it works, and where it does
# not says what to set. Nothing is run and nothing is sent to find out.
def auto_availability
  AutoTranslate.adapter
  return { 'available' => true } if AutoTranslate.permitted?

  { 'available' => false, 'problem' => 'translator_not_allowed', 'message' => t('cli.auto_translator_not_allowed').strip }
rescue AutoTranslate::Error => e
  { 'available' => false, 'problem' => e.code, 'message' => t("cli.auto_#{e.code}", detail: e.detail).strip }
end

# What a person is told of the differences `AutoTranslate.check` found.
def auto_warning_lines(warnings)
  none = t('cli.auto_nothing')
  warnings.map do |w|
    items = w[:items]
    case w[:code]
    when 'urls', 'images', 'numbers'
      t("cli.auto_warn_#{w[:code]}", missing: items[:missing].first(8).join(', ').then { |x| x.empty? ? none : x },
                                     extra: items[:extra].first(8).join(', ').then { |x| x.empty? ? none : x })
    else
      t("cli.auto_warn_#{w[:code]}", was: items[:was], now: items[:now])
    end
  end
end

def auto_warnings_json(warnings)
  lines = auto_warning_lines(warnings)
  warnings.each_with_index.map do |w, at|
    { 'code' => w[:code], 'message' => lines[at].strip }.merge(w[:items].transform_keys(&:to_s))
  end
end

# The translator asked for the post's words in `lang`: the state as
# `translate --json` gives it and the machine's text. Raises
# AutoTranslate::Error and nothing else of its own; refuses a post whose
# text cannot be written back.
def auto_translation(slug, lang, force:)
  raise AutoTranslate::Error, 'translator_not_allowed' unless AutoTranslate.permitted?

  state = translate_state(slug, lang)
  post = state['post']
  refuse(post['problem'], t('cli.auto_not_editable', slug: slug).strip) unless post['editable']
  refuse('already_written', t('cli.auto_already_written', slug: slug, lang: lang).strip) if post['written'] && !force
  # A post with neither a title nor words has nothing a translator could be
  # paid to translate.
  if AutoTranslate.body(post['original']).strip.empty? && post['original'][/^title:[ \t]*(\S.*)$/, 1].nil?
    refuse('nothing_to_translate', t('cli.auto_nothing_to_translate', slug: slug).strip)
  end
  yield state if block_given?
  result = AutoTranslate.translate(post['original'], lang_name: language_name(lang), lang_code: lang)
  # A language already written keeps its address: the translator may not
  # invent one (its `slug:` is emptied), and the text handed back shows the
  # one the language has, as `translate --json` does -- an empty line there
  # read as "no address" to whoever looked (the iOS app's trial, 18. 11.).
  # Only the header's: a `slug:` further down -- a code block showing a
  # header -- is the post's text, and a language with no address of its own
  # was moved to it (second fleet over 1.12, 01/8).
  header = ->(text) { text.to_s.match(/\A---[ \t]*\r?\n(.*?)^---[ \t]*\r?$/m) }
  kept = header.(post['text']).then { |m| m ? m[1][/^slug:[ \t]*(\S[^\r\n]*)/, 1].to_s.strip : '' }
  own = header.(result[:text])
  if !kept.empty? && own
    head = own[1].sub(/^slug:[ \t]*\r?$/) { "slug: #{kept}" }
    result[:text] = result[:text].sub(own[1]) { head }
  end
  [state, result]
end

# The same, said as the command line says things: a refusal whose words
# are the locale's.
def auto_translation!(slug, lang, force:, &before)
  auto_translation(slug, lang, force: force, &before)
rescue AutoTranslate::Error => e
  refuse(e.code, t("cli.auto_#{e.code}", detail: e.detail).strip)
end

# `translate <slug> --lang xx --auto --json`: the machine's text for a
# program to show, and nothing saved. It comes back through `add` of a file
# saying `edits:`, `base:` and `lang:`, as a hand-written one does.
def translate_auto_as_json(slug, lang, force: false)
  answer_json do
    state, result = auto_translation!(slug, lang, force: force)
    state['post']['text'] = result[:text]
    state['auto'] = state['auto'].merge('warnings' => auto_warnings_json(result[:warnings]))
    state
  end
end

# `translate <slug> --lang xx --auto`: the machine's text written to a
# file in tmp/ for `add` to take -- after the person has read it. Nothing is
# published and nothing is added: a translation nobody has read is not
# something to put on a site.
def cmd_translate_auto(slug, lang, force: false)
  dir = File.join(ROOT, 'tmp')
  # One of two posts sharing a slug is named by its year, in `edits:` and
  # in the file -- `add` refuses a bare slug two years hold, and the other
  # post's translation would land in the same file.
  year = NAMED_YEARS[slug]
  named = year && years_holding(slug).size > 1 ? "#{year}/#{slug}" : slug
  target = File.join(dir, "#{named.tr('/', '-')}.#{lang}.md")
  # Said once everything is known to be in order, and only then: the post,
  # the language, the translator. It used to be said first, over refusals.
  state, result = auto_translation!(slug, lang, force: force) do
    # A file from an earlier run not saved yet is the person's work -- read,
    # perhaps corrected by hand. Not replaced without being told to.
    refuse('pending_exists', t('cli.auto_pending_exists', path: "tmp/#{File.basename(target)}").strip) if File.exist?(target) && !force
    puts t('cli.auto_working', language: language_name(lang), seconds: AutoTranslate.seconds)
  end
  FileUtils.mkdir_p(dir)
  AtomicWrite.write(target, AutoTranslate.as_file(result[:text], slug: named, base: state['post']['base'], lang: lang))
  shown = "tmp/#{File.basename(target)}"
  puts t('cli.auto_saved', path: shown)
  auto_warning_lines(result[:warnings]).each { |line| warn line }
  puts t('cli.auto_read_then_add', path: shown)
end

# The post a bare `translate --auto` means: the newest one that is out.
def newest_published_slug
  found = Dir.glob(File.join(CONTENT_DIR, '*', '*.json')).filter_map do |file|
    post = JSON.parse(File.read(file, encoding: 'utf-8'))
    [post['date'].to_s, "#{File.basename(File.dirname(file))}/#{post['slug']}"] if post['state'] == PUBLISHED && !post['slug'].to_s.empty?
  rescue JSON::ParserError, SystemCallError
    nil
  end
  named = found.max&.last
  return nil unless named

  # Bare unless another year holds the slug too: then only the year says which.
  bare = named.split('/', 2).last
  years_holding(bare).size > 1 ? named : bare
end

# A file saying `edits: <slug>`, `base: <digest>` and `lang: <code>`: the
# translation as the app sends it back. The same save the editor's
# round-trip makes (apply_translation), with every question a refusal.
def translation_from_file(file, raw, meta, path, original_raw, post, json:, confined:)
  lang = meta['lang'].to_s.strip
  translate_language!(lang)
  slug = post['slug'].to_s
  _said, warnings = quietly(json, keep_stdout: true) do
    apply_translation(slug, lang, path, original_raw, post, raw, confined: confined, interactive: false)
  end
  # Consumed the way every other file handed over is: out of incoming/,
  # and from nowhere else. This deleted the file wherever it lay -- the
  # one path of four that did, and on a Mac a text written beside the
  # blog is quite possibly the only copy (fleet trial, 8. 10. 2026).
  cleanup_incoming({}, [file])
  deployed, more = quietly(json) { rebuild_and_deploy(t('cli.updating_preview')) }
  if json
    written = JSON.parse(File.read(path, encoding: 'utf-8'))
    puts JSON.pretty_generate(acted_answer(path, warnings + more, rebuilt: deployed)
                                .merge('lang' => lang, 'translation_url' => translation_preview_url(written, lang)))
  else
    puts t('cli.translate_saved', lang: lang, slug: slug)
    print_translation_preview(path, lang)
  end
end

# In a terminal, with a translator set up and nothing written in the
# language yet, the editor may start from the machine's text -- a question
# first, because it is paid for and sent away. nil: by hand, as ever;
# :cancel: the person backed out; otherwise { text:, warnings: }. A
# translation that fails says why and leaves the editor to the person.
def auto_for_editor(post, lang, entry)
  return nil unless Array(entry['content']).empty? && Tui.interactive?
  return nil unless AutoTranslate.configured? && AutoTranslate.permitted?

  answer = Tui.key_choice(t('cli.auto_ask'), escape: :cancel)
  return :cancel if answer == :cancel
  return nil unless answer == t('cli.auto_key')

  puts t('cli.auto_working', language: language_name(lang), seconds: AutoTranslate.seconds)
  original = translation_skeleton({ 'title' => post['title'].to_s, 'slug' => post['slug'],
                                    'content' => LinkCard.split(post['content']).last }, nil)
  AutoTranslate.translate(original, lang_name: language_name(lang), lang_code: lang)
rescue AutoTranslate::Error => e
  puts t('cli.auto_fallback', reason: t("cli.auto_#{e.code}", detail: e.detail).strip)
  nil
end

# What looks wrong with the machine's text, as notes in the editor.
def auto_notes(warnings)
  return '' if warnings.empty?

  "\n" + auto_warning_lines(warnings).map { |line| "// #{line}" }.join("\n") + "\n"
end

# `path:` is the draft dialog's (#66): the post it is showing, which a
# second post sharing the slug in another year must not stand in for.
def cmd_translate(slug, lang, path: nil)
  path ||= find_post_path(slug)
  abort t('cli.post_not_found', slug: slug) unless path

  translate_language!(lang)

  original_raw = File.read(path, encoding: 'utf-8')
  post = JSON.parse(original_raw)
  year = File.basename(File.dirname(path))
  media_dir = File.join(MEDIA_DIR, year, slug)

  entry = post.dig('translations', lang)
  entry = {} unless entry.is_a?(Hash)
  # Offered back the way `add` and `edit` offer theirs: this command writes
  # a buffer on every abort (a taken address, a reserved root, a post that
  # changed underneath), and a buffer nobody is ever offered is a promise
  # the next successful save of any post quietly breaks.
  restored = offer_editor_buffer('translate', "#{slug}@#{lang}", year)
  skeleton = translation_skeleton(entry, media_dir)
  # Nothing written in this language yet: the post's own words come in as
  # `//` lines, which the editor drops on the way back like every other
  # note. Translating with the original in the buffer beats translating
  # from a second window -- and because the lines are dropped, a
  # translation left half-done cannot save the original text as if it
  # were this language's.
  # The original comes along for as long as there is no text to work from:
  # the first time, and every time after a save that got as far as a
  # title. It used to come the first time only -- and the first time was
  # the title -- so the body was then written with the original in
  # another window, which is what these lines are there to spare.
  machine = restored ? nil : auto_for_editor(post, lang, entry)
  if machine == :cancel
    puts t('cli.cancelled')
    puts
    return
  end
  opened_with = if restored then restored
                elsif machine
                  # The machine's text to read and mend; what it found to doubt, and the original, as `//`
                  # notes the editor drops on the way back.
                  machine[:text] + auto_notes(machine[:warnings]) + original_as_notes(post, media_dir)
                else
                  Array(entry['content']).empty? ? skeleton + original_as_notes(post, media_dir) : skeleton
                end
  raw = edit_in_editor(opened_with, t('cli.translate_hint', lang: lang, title: post['title'].to_s),
                       { 'kind' => 'translate', 'slug' => "#{slug}@#{lang}", 'year' => year }, untouched: [skeleton])
  # 🪤 Against the buffer WITHOUT the notes as well: the editor strips
  # `//` lines on the way back, so a buffer that was carrying the original
  # NEVER returns the bytes it went in with -- and an untouched editor
  # then read as "everything was deleted", which takes the language off
  # the post and rebuilds the site to say so.
  if machine && raw.strip == machine[:text].strip
    # Closed without a change: read, and either left as it is or not wanted.
    # An editor cannot say which, so it is asked.
    unless Tui.yes?(Tui.key_choice(t('cli.auto_confirm_as_is')))
      puts t('cli.no_changes')
      puts
      return
    end
  elsif raw == opened_with || raw == skeleton
    puts t('cli.no_changes')
    puts
    return
  end

  said = apply_translation(slug, lang, path, original_raw, post, raw)
  discard_editor_buffer
  puts
  puts said
  return maybe_rebuild unless draft?(post)

  rebuild_and_deploy(t('cli.updating_preview'))
  print_translation_preview(path, lang)
end

# Where the translation just written can be read (#67). `add` and `edit`
# end a draft on its preview address; `translate` rebuilt the preview and
# said nothing of where it was, so the one page the writer wanted to look
# at next had to be found by hand. The address is the language's own:
# the site's root for the post's own words, /<code>/ for these. Nothing
# when the save took the language off the post.
def print_translation_preview(path, lang)
  post = JSON.parse(File.read(path, encoding: 'utf-8'))
  if SITE_BASE_URL.to_s.empty? && draft?(post) && Translations.written?(post.dig('translations', lang))
    warn t('cli.base_url_missing_preview')
    return
  end
  return unless translation_preview_url(post, lang)

  site_path = translation_draft_path(post, lang)
  shown = "#{SITE_BASE_URL.to_s.chomp('/')}#{site_path}"
  puts Tui.paint(t('cli.preview_label', url: shown), :cyan)
  puts_local_preview_hint(site_path)
  # The code the draft dialog shows, here too (#80): the translation's page
  # is the one a person wants to look at on a phone, and the address is as
  # long as the draft's own. Only where it can do its job -- a draft, in a
  # terminal, on a site with a real address.
  if props_qr_available?(post) && (qr = QrCode.render(shown))
    puts
    puts qr
    puts Tui.paint(t('cli.qr_hint'), :dim)
  end
  puts
end

# The save itself: the words of one language parsed, checked for an
# address another post has, and written onto the post -- or taken off it
# when both the title and the body are empty. Returns the sentence said.
# `confined:` is the file route's: a picture may be named only by a bare
# name, and none at all here, since a translation carries no media.
def apply_translation(slug, lang, path, original_raw, post, raw, confined: false, interactive: true)
  year = File.basename(File.dirname(path))
  media_dir = File.join(MEDIA_DIR, year, slug)
  entry = post.dig('translations', lang)
  entry = {} unless entry.is_a?(Hash)
  meta, body = MarkdownParser.parse_frontmatter(raw)
  blocks, media_files, missing = begin
    MarkdownParser.parse_body(body, media_dir, incoming_dir: confined ? nil : INCOMING_DIR, confined: confined)
  rescue MarkdownParser::Rejected => e
    # As for the post's own text (apply_post_edit): a refusal the caller
    # can read, where this let the exception out as a failed engine.
    refuse('bad_markdown', e.message)
  end
  if confined
    refuse('media_unsupported', t('cli.translate_media_unsupported')) if missing.any?
  else
    wait_for_missing_images(missing)
  end
  refuse('media_unsupported', t('cli.translate_media_unsupported')) unless media_files.empty?

  title = meta['title'].to_s.strip
  translations = post['translations'].is_a?(Hash) ? post['translations'].dup : {}
  # The old addresses of this language's text, held here so that both
  # branches below can see them.
  owed = Array(entry[Translations::FORMER_KEY]).map(&:to_s).reject { |former| former.strip.empty? }
  inherited = []
  if title.empty? && blocks.empty?
    translations.delete(lang)
    said = t('cli.translate_removed', lang: lang, slug: slug)
    # Taking the language off takes its page away, and with the page went
    # the addresses that text was owed a redirect at: the entry was
    # deleted whole, list and all. They are not this language's to lose --
    # somebody still follows them. They go to the post's own list, where
    # an old address leads to the post itself: the same words in another
    # language rather than nothing.
    inherited = owed - Array(post['former_slugs']).map(&:to_s)
    # ...and the address the text stood at until this moment, an old
    # address from now on like the rest: taking the language off left it
    # answering nothing, with nothing for `check` to find (third fleet,
    # 10. 10. 2026). Not where the text stood at the post's own slug -- the
    # tree of that language shows the post there as it is.
    if !draft?(post) && !PostAddress.page?(post)
      stood = Translations.for_lang(post, lang)['address_slug'].to_s
      unless stood.empty? || stood == post['slug'].to_s
        inherited |= ["#{PostAddress.date_year(post)}/#{stood}"] - Array(post['former_slugs']).map(&:to_s)
      end
    end
    said += " #{t('cli.translate_removed_addresses', count: inherited.size)}" unless inherited.empty?
  else
    # What the new text left alone is saved as it was stored. A
    # translation's blocks carry what markdown cannot say exactly as the
    # post's own do -- a paragraph's kind, a video's poster and player --
    # and this save rebuilt every one of them from the text: on a real
    # archive 67 of 130 translations changed by being saved unchanged, and
    # eight lost a whole block (fleet, 9. 10. 2026). keep_untouched_blocks
    # is the rule the post's own text has had since the first fleet.
    blocks = keep_untouched_blocks(blocks, entry['content'], media_files, media_dir)
    # ...and what would still be gone is asked about, or refused. At a
    # keyboard anything that goes is a question; from a file only what its
    # author never saw going -- a link card, a player with no address to
    # write, which the text this was edited from did not show.
    lost = blocks_lost(entry['content'], blocks)
    unless interactive
      never_seen = unwritable_translation(entry, media_dir)
      lost = larger_loss(never_seen, unchosen_loss(entry['content'], blocks, media_dir)) if never_seen
    end
    if lost.any?
      summary = content_loss_summary(lost)
      refuse('content_lost', t('cli.content_lost_from_file', summary: summary)) unless interactive
      puts
      puts t('cli.content_loss_warning', summary: summary)
      print t('cli.confirm_continue_yes', word: t('cli.confirm_word'))
      abort t('cli.cancelled_nothing_saved') unless $stdin.gets&.strip&.downcase == t('cli.confirm_word')
    end
    one = {}
    one['title'] = title unless title.empty?
    one['content'] = blocks unless blocks.empty?
    # The address this language serves the post at: made from the
    # translated title the first time, then LEFT ALONE. A post's own slug
    # works that way for the same reason -- an address that follows a
    # title somebody corrected is an address that breaks every link to it.
    # Typed into the header, it is what the author says it is.
    chosen = meta['slug'].to_s.strip
    address = if !chosen.empty?
                Slug.slugify(chosen)
              elsif !entry['slug'].to_s.strip.empty?
                entry['slug'].to_s.strip
              else
                Slug.slugify(title)
              end
    address = post['slug'].to_s if address.empty?
    # The same 200-byte ceiling `add` and `rename` keep, and for the reason
    # they both wrote down: past it mkdir dies with a raw ENAMETOOLONG in
    # the middle of writing the site, naming no post. Cut on a word
    # boundary where there is one, exactly as cmd_add cuts.
    if address.bytesize > 200
      address = address[0, 200]
      address = address.sub(/-[^-]*\z/, '') if address.rindex('-')&.>(120)
      address = address.sub(/-+\z/, '')
    end
    one['slug'] = address
    # A text that was out at one address and is given another owes the
    # old one a redirect, as a post renamed by its own slug does
    # (rename_apply). Nothing wrote that down: the list below was "for the
    # merge, which is done by hand", so `slug:` changed in this header --
    # a line the engine itself puts there -- left the page the language
    # had stood at answering nothing, with no warning and nothing for
    # `check` to find (trial of an upgrade, 9. 10. 2026). The address it
    # WAS served at, asked the way the build asks. A page has no year in
    # its address and this list has no way to say one: there the old
    # address is still the author's to keep (redirect_from). A text that
    # had no page yet -- a title and nothing under it -- had no address
    # either: for_lang answers with the post itself for it, which carries
    # none.
    #
    # 🪤 Nothing is ever taken OUT here, the address the text stands at
    # now included. This used to drop it, "so a text renamed back does not
    # redirect to itself" -- but the list is served in two places, the
    # language's tree and the root of the site, and at the root the text's
    # own address is an old one like any other: it is where the text stood
    # as a post of its own before it was merged into this one. All 68
    # merged posts of sean.cz carry exactly that entry, and the first save
    # of such a text, changed or not, deleted its redirect -- no warning,
    # nothing for `check` to find (third fleet, 10. 10. 2026). In its own
    # tree the build has the page there and writes no redirect over it.
    if !draft?(post) && !PostAddress.page?(post)
      year = PostAddress.date_year(post)
      was = Translations.for_lang(post, lang)['address_slug'].to_s
      owed |= ["#{year}/#{was}"] unless was.empty? || was == address
    end
    # The entry is written anew on every save -- and the old addresses this
    # language's text is owed redirects at are not something a save may
    # drop. They are not text and no editor shows them, so they are carried
    # across untouched (Translations.former_slugs).
    one[Translations::FORMER_KEY] = owed unless owed.empty?
    # ...and so is anything else the entry holds that this save does not
    # write: a key somebody put there by hand, or one a later version
    # will. The words are the editor's to replace; the rest is not.
    entry.each { |key, value| one[key] = value unless one.key?(key) || Translations::TEXT_KEYS.include?(key) || key == Translations::FORMER_KEY }
    # ...and the one text key no editor shows: a summary written for this
    # language by hand. The save has nothing to replace it with, and it
    # was the only key of a translation the documentation names that a
    # save dropped.
    one['excerpt'] = entry['excerpt'] if entry.key?('excerpt') && !one.key?('excerpt')
    # A PAGE lives in the root of its language, which is where the engine
    # keeps its own names: a page addressed `assets` in German would be
    # written over /de/assets/ and take the stylesheet down with it. The
    # build refuses such a page in the site's own language and says so;
    # this is the same refusal, one language further in.
    if PostAddress.page?(post) && PostAddress::RESERVED_ROOT_SEGMENTS.include?(address.downcase)
      refuse('address_reserved', t('cli.translate_address_reserved', address: address))
    end
    # Two posts at one address is the one thing an address may not do, and
    # in this language the other posts' addresses are their own translated
    # ones. Refused rather than made unique behind the author's back: they
    # chose these words, and the header is where they can choose others.
    # 🪤 Asked of the address the post will have when it is OUT, not of the
    # one it has now: a draft is served under its token, so comparing
    # today's addresses found nothing for exactly the posts people
    # translate -- drafts -- and the collision then stopped the next build
    # instead, in the language being built and with the site undeployable.
    wanted = published_address(post, address)
    clash = PathGlob.under(CONTENT_DIR, '*', '*.json').find do |file|
      other = begin
        JSON.parse(File.read(file, encoding: 'utf-8'))
      rescue StandardError
        nil
      end
      next false unless other.is_a?(Hash) && other['slug'].to_s != post['slug'].to_s
      # Only a post with WORDS in this language has a page in its tree. One
      # that was never written in it is listed there and read at its own
      # address, so the address it would have here is nobody's -- and this
      # refused it all the same, saying a post "has that address in this
      # language" about a post with no page in the language at all.
      next false unless Translations.languages(other).include?(lang.to_s)

      localized = Translations.for_lang(other, lang)
      published_address(localized, localized['address_slug']) == wanted
    end
    refuse('address_taken', t('cli.translate_address_taken', address: address, slug: File.basename(clash.to_s, '.json'))) if clash
    translations[lang] = one
    said = t('cli.translate_saved', lang: lang, slug: slug)
  end
  updated = post.dup
  translations.empty? ? updated.delete('translations') : updated['translations'] = translations
  updated['former_slugs'] = Array(post['former_slugs']) + inherited unless inherited.empty?

  abort_if_post_changed(path, original_raw, slug)
  # The text as it was, kept before it is written over -- what every save
  # of the post's own text does, and what `[v]` restores from. A
  # translation had no way back at all: no version was kept, and a
  # language taken off left no file on the disk that held its words.
  PostVersions.keep(path, content_dir: CONTENT_DIR)
  AtomicWrite.write_json(path, updated)
  said
end

def cmd_edit(slug)
  edit_post(slug)
  # Re-resolved AFTER the edit on purpose: a rename inside the editor moves
  # the file, so the path captured before it would be stale. Everything
  # downstream then works from this one.
  path = find_post_path(slug)
  return unless path

  draft_decision_loop(slug, path: path) if draft?(JSON.parse(File.read(path, encoding: 'utf-8')))
end

# The date of the post a command is about, or a sentence and an exit.
#
# `check` names an unparseable date cleanly, and `check --repair` says
# outright that putting it right is the author's decision -- and then the
# two commands that would let them do it, `props` and `edit`, died on a raw
# Ruby backtrace out of Time.parse. A day/month swap (2026-31-06) is an
# ordinary typo for anyone used to DD-MM, and hand-editing a post's JSON is
# a documented workflow.
#
# The listings that walk every post keep their own `rescue next`: one
# unreadable file must not hide the rest of the archive from its owner.
def post_time!(post)
  Time.parse(post['date'].to_s)
rescue ArgumentError, TypeError
  # Through `refuse`, so a --json run answers with an object like every
  # other refusal there: a date nobody can read is exactly the state a
  # phone meets and cannot report, because prose on stderr with exit 1 is
  # indistinguishable from the engine having fallen over.
  refuse('date_unreadable',
         t('cli.post_date_unreadable', slug: post['slug'].to_s, value: post['date'].inspect))
end

# The header and the body `edit` opens a post with. `drafts --json` hands
# the same text to the phone, with media_dir nil so a picture is named by
# its bare file name -- what the untrusted parser takes back, and all a
# phone should learn about where the server keeps its media.
def edit_markdown_for(post, media_dir)
  edited_card, = split_link_card(post['content'])
  frontmatter = build_frontmatter(
    title: post['title'].to_s,
    tags: tags_to_frontmatter(post['tags']),
    type: post['type'],
    # Shown with its current value so the author can see the state, not
    # just set it -- and only for a published post: pinning a draft that
    # nothing links to yet would have nowhere to show.
    # A draft is offered the key only if it already carries a pin --
    # otherwise pinning something nobody can see yet has nowhere to show.
    # Offering it when set matters: without the line in the header, saving
    # would drop a pin the post had (unpublish keeps it).
    pinned: (draft?(post) && !truthy_frontmatter?(post['pinned'])) ? nil : truthy_frontmatter?(post['pinned'] || 'false'),
    unlisted: (draft?(post) && !PostAddress.flag?(post['unlisted'])) ? nil : PostAddress.flag?(post['unlisted']),
    # Shown on a site that uses heroes, or on a post that has already said
    # something of its own -- and it has to be shown in the second case
    # even when the site doesn't, because a header without the line saves
    # the post without it, which is exactly how this field went missing
    # before it was here at all.
    hero: hero_frontmatter_value(post),
    # Offered only where it already is: turning a post into a page moves
    # its address, so it is not something to hand somebody as a checkbox
    # on every edit. Shown when set, so that saving cannot silently
    # un-page a page.
    page: PostAddress.flag?(post['page']) ? true : nil,
    # Both shown only when set, for the reason the pin is: a key on every
    # new post suggests every post needs an answer, and almost none do.
    series: post['series'].to_s.strip.empty? ? nil : post['series'].to_s.strip,
    series_part: post['series_part'],
    toc: post['toc'].nil? ? nil : truthy_frontmatter?(post['toc']),
    # Only for a post that opens with one, and then all three lines,
    # because the header is what the save rebuilds from.
    link: edited_card&.fetch('url', nil),
    link_title: edited_card && edited_card['title'].to_s,
    link_description: edited_card && edited_card['description'].to_s
  )
  # The card is in the header above, so the body is what is left after it.
  # Handing the whole content to the writer would drop the card on the
  # floor -- markdown has no form for it -- and the save would then ask
  # whether to lose the thing the author never touched.
  body = MarkdownWriter.blocks_to_markdown(split_link_card(post['content']).last, media_dir)
  frontmatter + body
end

def edit_post(slug, path: nil)
  path ||= find_post_path(slug)
  abort t('cli.post_not_found', slug: slug) unless path

  # Kept to compare against just before the save: an editor session is
  # open-ended, and the scheduled-publish cron runs every 15 minutes. The
  # post below was read BEFORE the editor opened, so writing it back after
  # the cron published the post would revert it to a scheduled draft, drop
  # the announcement URL it just stored, and let the next cron run publish
  # -- and announce -- the same post a second time.
  original_raw = File.read(path, encoding: 'utf-8')
  post = JSON.parse(original_raw)
  year = File.basename(File.dirname(path))
  media_dir = File.join(MEDIA_DIR, year, slug)

  # Unreadable dates refuse here, before the editor opens on them.
  post_time!(post)

  # Recovery is offered per post, not per command: text left over from
  # `edit <this slug>` continues here, text from anything else is named
  # rather than restored (see offer_editor_buffer).
  restored = offer_editor_buffer('edit', slug, year)
  opened_with = restored || edit_markdown_for(post, media_dir)
  raw = edit_in_editor(opened_with, FRONTMATTER_HINT, { 'kind' => 'edit', 'slug' => slug, 'year' => year })

  # Same no-op guard as cmd_add: editor closed without saving (or saved
  # untouched) means nothing to do -- skip the save and the rebuild question.
  if raw == opened_with
    # Same as cmd_add: an untouched editor wrote no buffer, so there is
    # nothing of this session's to clean up and possibly something of an
    # earlier one's to protect.
    # Same as cmd_add, and for the same reason: after [c] the buffer is
    # still there and `restored` cannot see it.
    puts t('cli.buffer_still_kept', path: EDITOR_BUFFER_PATH) if File.exist?(EDITOR_BUFFER_PATH)
    puts t('cli.no_changes')
    puts
    return
  end

  new_path, updated = apply_post_edit(slug, path, post, original_raw, raw, interactive: true)
  puts
  puts t('cli.edited_label', path: new_path)
  draft?(updated) ? rebuild_and_deploy(t('cli.updating_preview')) : maybe_rebuild
end

# What saving `blocks` over the post would drop, by block type and by
# formatting span. Shared by the save and by `drafts --json`, which marks a
# draft the phone cannot edit without losing something.
#
# Checks for a drop in every block type, not just images: markdown can't
# express a link card or a foreign embed (Instagram), so saving would
# otherwise silently delete them.
# ...and every formatting SPAN inside them. docs/architecture.md lists
# `small`, `mention` (carrying an account URL) and `color` (carrying a hex)
# as span types accepted from imports, and the build renders all three --
# a mention becomes a real link. MarkdownWriter has no markdown form for
# any of them, so wrap_markdown falls through to the bare text: the words
# survive and the span, with whatever it carried, is gone. The block
# stayed a text block, so counting block types alone said nothing had
# happened and no confirmation was asked for.
def edit_content_loss(post, blocks, new_card)
  # ⚠️ The card the header just created does not stand in for one the body
  # dropped. Counting by type alone, an edit that ADDS `link:` to a post
  # whose second link block markdown cannot write keeps the total at one
  # and says nothing -- the post loses the imported card silently, which
  # is the exact failure this guard exists to prevent. So the comparison
  # is made on the blocks as the editor saw them: without the card that
  # was lifted into the header, and without the one put back from it.
  blocks_lost(split_link_card(post['content']).last, new_card ? blocks.drop(1) : blocks)
end

# What `after` has less of than `before`, by block type and by span.
def blocks_lost(before, after)
  counts = lambda do |list|
    Array(list).each_with_object(Hash.new(0)) do |b, h|
      next unless b.is_a?(Hash)

      h[['block', b['type']]] += 1
      spans = Array(b['formatting']) + Array(b['items']).flat_map { |i| i.is_a?(Hash) ? Array(i['formatting']) : [] }
      spans.each { |f| h[['span', f['type']]] += 1 if f.is_a?(Hash) }
    end
  end
  was = counts.call(before)
  now = counts.call(after)
  was.filter_map { |type, n| [type, n - now[type]] if n > now[type] }
end

# What one stored block holds that its own text cannot say: what is gone
# once the block is written out and read back. Counted on the block
# without what says nothing -- a span an import wrote down twice, a span
# of no length -- or a paragraph with one bold range noted twice would be
# "1x bold" about to be lost by an edit that loses nothing.
def unsayable_in(block, media_dir)
  empty = ->(span) { span.is_a?(Hash) && span['start'].is_a?(Integer) && span['end'].is_a?(Integer) && span['end'] <= span['start'] }
  tidy = ->(spans) { spans.reject(&empty).uniq }
  said = block.dup
  said['formatting'] = tidy.call(said['formatting']) if said['formatting'].is_a?(Array)
  if said['items'].is_a?(Array)
    said['items'] = said['items'].map { |item| item.is_a?(Hash) && item['formatting'].is_a?(Array) ? item.merge('formatting' => tidy.call(item['formatting'])) : item }
  end
  back, = MarkdownParser.parse_body(MarkdownWriter.blocks_to_markdown([block], nil).to_s, media_dir, incoming_dir: nil, confined: true)
  blocks_lost([said], back)
rescue StandardError, SystemExit
  blocks_lost([block], [])
end

# What a save takes away that its author did not choose to. A block the
# save does not keep as it stood was removed or rewritten -- and with it
# goes what its text never showed: a mention an import made of "@pavel",
# small print, a card markdown has no words for. The words of such a
# block are the author's to change; what they could not see they could
# not have meant to lose. A block kept as stored loses nothing, and a
# plain paragraph taken out is the edit.
def unchosen_loss(before, stored, media_dir)
  gone = Array(before).select { |block| block.is_a?(Hash) && Array(stored).none? { |kept| kept.equal?(block) } }
  gone.each_with_object(Hash.new(0)) { |block, sum| unsayable_in(block, media_dir).each { |kind, n| sum[kind] += n } }.to_a
end

# Two counts of loss as one: each kind as many times as the larger says.
def larger_loss(one, other)
  (one + other).each_with_object(Hash.new(0)) { |(kind, n), sum| sum[kind] = [sum[kind], n].max }.to_a
end

# The same question for the words of one language: what its text cannot
# say, and a save of that text back untouched would therefore drop. Asked
# of the blocks as a save would STORE them -- with every block the text
# left alone kept as it was -- so a paragraph's kind or a video's player
# is no loss here; a link card or a player with no address to write is.
# nil when the text cannot be read back at all.
def unwritable_translation(entry, media_dir)
  _, body = MarkdownParser.parse_frontmatter(translation_skeleton(entry, nil))
  blocks, = MarkdownParser.parse_body(body, media_dir, incoming_dir: nil, confined: true)
  blocks_lost(entry['content'], keep_untouched_blocks(blocks, entry['content'], {}, media_dir))
rescue MarkdownParser::Rejected, MarkdownParser::ConfinedPath, SystemExit
  nil
end

# What the post holds that its own text cannot say: what would be gone
# after saving that text back untouched. This is the loss nobody chose,
# and the whole of what a save from a file is refused for -- the same
# question `drafts --json` and `edit --json` answer before the text is
# handed out (draft_problem). nil when the post's text cannot be read
# back at all: then nothing was handed out either, and the caller keeps
# the stricter count.
def unwritable_content(post, media_dir)
  # Pictures by bare name, as the text is handed out (draft_entry).
  meta, body = MarkdownParser.parse_frontmatter(edit_markdown_for(post, nil))
  blocks, = MarkdownParser.parse_body(body, media_dir, incoming_dir: nil, confined: true)
  card = link_card_from_frontmatter(meta)
  blocks.unshift(card) if card
  # Asked of the blocks as a save would STORE them, with every block the
  # text left alone kept as it stood -- as unwritable_translation asks.
  # Asked of the text read back, this named what no save loses any more:
  # a bold range an import wrote down twice, a link of no length, an
  # attachment the text reads as a paragraph with a link. Five of the
  # eleven posts a real archive refused were refused for that, and saved
  # all the same would have been the same file (second fleet, 9. 10. 2026).
  edit_content_loss(post, keep_untouched_blocks(blocks, post['content'], {}, media_dir), card)
rescue MarkdownParser::Rejected, MarkdownParser::ConfinedPath, SystemExit
  nil
end

# The losses named as the author knows them, in the site's language: the
# summary used to be built as "1x small span", the schema's words, on a
# Czech screen. A type the locale has no name for -- something a future
# import brings -- is still named, by its schema word.
def content_loss_summary(lost)
  lost.map do |(kind, type), n|
    t('cli.content_loss_item', count: n,
                              kind: I18n.lookup("cli.content_kind.#{kind}.#{type}") || type.to_s)
  end.join(', ')
end

# Everything `edit` does once it holds the new text: read it back, refuse
# what cannot be saved, write the post and its media, keep the version it
# replaces. Answers with the path the post now lives at and the post.
#
# interactive: false is the way in for a file that names the post it edits
# (`add` of a file carrying `edits:`, which is how the phone saves a
# draft): every question becomes a refusal, because there is nobody to
# answer it. confined: the untrusted parser -- pictures by bare name, from
# the post's own media or from incoming/, and nothing else on the machine.
def apply_post_edit(slug, path, post, original_raw, raw, interactive:, confined: false, extra_keys: [],
                    consume: [], receipt: nil)
  year = File.basename(File.dirname(path))
  media_dir = File.join(MEDIA_DIR, year, slug)
  date = post_time!(post)

  meta, new_body = MarkdownParser.parse_frontmatter(raw)
  abort_on_double_frontmatter(new_body)
  abort_on_unknown_frontmatter(meta, interactive: interactive, extra: extra_keys)

  new_date = meta['date'].to_s.empty? ? date : parse_frontmatter_date!(meta['date'], interactive: interactive)
  new_title = meta['title'].to_s.empty? ? nil : meta['title']
  new_tags = tags_from_frontmatter(meta['tags'])
  new_type, new_page = frontmatter_type_and_page(meta)

  blocks, media_files, missing = begin
    MarkdownParser.parse_body(new_body, media_dir, incoming_dir: INCOMING_DIR, confined: confined)
  rescue MarkdownParser::Rejected => e
    refuse('bad_markdown', e.message)
  rescue MarkdownParser::ConfinedPath => e
    refuse('bad_reference', t('cli.bad_reference', reference: e.reference))
  end
  # Nobody is at a keyboard to upload what is missing: the same refusal
  # `add` of a file gives, and nothing is written.
  if interactive
    wait_for_missing_images(missing)
  elsif missing.any?
    refuse('missing_images', t('cli.add_file_missing_images',
                               files: missing.map { |m| File.basename(m) }.join(', '), dir: INCOMING_DIR))
  end
  new_card = link_card_from_frontmatter(meta)
  blocks.unshift(new_card) if new_card
  heic_consumed = convert_heic_attachments(blocks, media_files)
  video_names = {}
  heic_consumed += remux_video_attachments(blocks, media_files, video_names)
  check_attachment_sizes(media_files, video_names)
  check_video_playback(media_files, video_names)
  fill_image_dimensions(blocks, media_files, media_dir)
  restore_posters(blocks, post['content'])
  restore_media_src(blocks, post['content'])
  # Before the lookup, not after it: a player the post already has is not
  # worth a network call, and asking anyway is what made an edit depend on
  # a service answering.
  restore_embed_lookups(blocks, post['content'])
  resolve_embed_lookups(blocks)
  blocks = keep_untouched_blocks(blocks, post['content'], media_files, media_dir)

  lost = edit_content_loss(post, blocks, new_card)
  # From a file the question is a different one. At a keyboard anything
  # that goes is asked about, and a yes is cheap. A file has nobody to
  # ask -- and what it must not do is lose what its author never saw
  # going: a card or a span markdown has no words for. A paragraph, a
  # picture or a rule the author took out of the text they were shown is
  # not that; it is the edit. Counting it as a loss meant a post could
  # not be made SHORTER from the app at all (fleet, 8. 10. 2026).
  unless interactive
    # Two things, and the larger of them: what saving the text back
    # untouched would lose (which is why such a post was not offered for
    # editing), and what THIS save loses in the blocks it rewrote.
    never_seen = unwritable_content(post, media_dir)
    lost = larger_loss(never_seen, unchosen_loss(split_link_card(post['content']).last, blocks, media_dir)) if never_seen
  end
  if lost.any?
    summary = content_loss_summary(lost)
    # Without a keyboard there is nobody to say "yes, lose it": refused,
    # nothing written. The phone is offered no such draft in the first
    # place (`drafts --json` marks it), so this is the second line.
    refuse('content_lost', t('cli.content_lost_from_file', summary: summary)) unless interactive
    puts
    puts t('cli.content_loss_warning', summary: summary)
    # The word is compared against the locale's own confirm_word -- the
    # Czech prompt says to type "ano", so comparing against a hardcoded
    # 'yes' aborted exactly the users who followed the instruction.
    print t('cli.confirm_continue_yes', word: t('cli.confirm_word'))
    abort t('cli.cancelled_nothing_saved') unless $stdin.gets&.strip&.downcase == t('cli.confirm_word')
  end

  new_year = new_date.year.to_s
  new_dir = File.join(CONTENT_DIR, new_year)
  FileUtils.mkdir_p(new_dir)
  new_path = File.join(new_dir, "#{slug}.json")
  new_media_dir = File.join(MEDIA_DIR, new_year, slug)

  updated = {
    'slug' => slug,
    'title' => new_title,
    'date' => new_date.iso8601,
    'state' => post['state'] || 'published',
    'tags' => new_tags,
    'content' => blocks,
    'source' => post['source'] || { 'platform' => 'manual' }
  }
  updated['type'] = new_type if new_type
  updated['pinned'] = true if truthy_frontmatter?(meta['pinned'])
  updated['unlisted'] = true if PostAddress.flag?(meta['unlisted'])
  # Deleting the line is how a post says "no opinion", and the value is
  # kept whichever way it points -- exactly as `toc` is kept below.
  #
  # It used to be dropped whenever it AGREED with layout.hero, which read
  # `hero: false` on a site that shows no heroes as a post saying nothing:
  # the properties screen offers three states, and this threw the third one
  # away on the next edit. Nothing looked different at the time -- the post
  # renders the same either way while the site agrees -- so the loss showed
  # up only the day layout.hero was flipped, when every post that had said
  # "not me" grew a lead image.
  #
  # The one value still not written back is the one the header FILLED IN.
  # hero_frontmatter_value shows the site's answer to a post that has no
  # opinion of its own, so that the state can be read as well as changed,
  # and a line left exactly as it was found must not freeze that answer
  # into the post. Asked of the post as it was READ, not of the value
  # alone: a post that carries `hero:` typed it itself, whatever it says.
  # An empty `hero:` is silence too, on the same rule as `toc`.
  if meta.key?('hero') && !meta['hero'].to_s.strip.empty?
    hero_wanted = truthy_frontmatter?(meta['hero'])
    filled_in = !post.key?('hero') && hero_frontmatter_value(post) == hero_wanted
    updated['hero'] = hero_wanted unless filled_in
  end
  updated['page'] = true if new_page
  # Written as typed: the series name is a display name (the slug for its
  # address is derived at build time), and the part number is an override
  # for the rare post published out of order.
  updated['series'] = meta['series'].to_s.strip unless meta['series'].to_s.strip.empty?
  part = Series.part_number(meta['series_part'])
  updated['series_part'] = part if part
  warn t('cli.series_part_unreadable', value: meta['series_part'].to_s.strip) if part.nil? &&
                                                                                 !meta['series_part'].to_s.strip.empty?
  # Only stored when it disagrees with the engine's own judgement, so the
  # ordinary post carries no line about a table of contents it was never
  # going to have.
  updated['toc'] = truthy_frontmatter?(meta['toc']) if meta.key?('toc') && !meta['toc'].to_s.strip.empty?
  # Same survival rule as the announcement URLs below: former_slugs is not
  # representable in the frontmatter, so a save that forgot to carry it
  # over would silently break every redirect the post has accumulated --
  # and dropping unpublished_from would lose the redirect an unpublished
  # post's old address is still owed.
  #
  # The post's CURRENT address is subtracted, exactly as Publishing.publish
  # and rename_post do: a date edit that moves the post across a year keeps
  # the same slug, so "new_year/slug" would otherwise sit in its own
  # former_slugs and the build would try to redirect the live page to
  # itself -- a warning that fires on every build and no later edit clears.
  #
  # A date edit that moves a PUBLISHED post into another year also vacates
  # its old public address -- /posts/2019/slug/ stops being generated the
  # moment the post becomes /posts/2020/slug/. That is the same debt a
  # rename creates, and the stub mechanism has always been able to pay it;
  # nothing was writing the entry, so the old link just died. A draft
  # vacates nothing, exactly as in rename_post.
  # Both lists come across first, because what the save owes is decided
  # against what the post already carries -- and then the debt is asked of
  # PostAddress in both directions: the address the post HAD, and the one
  # the save gives it.
  #
  # Asking only about the year was the hole. `type: page` typed into the
  # frontmatter -- or deleted from it, which the editor shows precisely so
  # that saving cannot silently un-page a page -- moves a post between
  # /posts/2026/slug/ and /slug/ without touching the date. Every link to
  # the address it left then died with no stub behind it, and this is the
  # one path of the five that was still working it out on its own.
  # Same guard as Publishing.publish: a date edit that moves the post
  # into a year where another post already owns this slug must not
  # overwrite that post's JSON (and displace its media directory).
  # Asked on every save, not only when the folder changes: typing
  # `type: page` into the frontmatter moves the post to /slug/ without
  # moving its file anywhere, and the address it lands on can already be
  # a page's. The build refuses to run on that, so the save that made it
  # would be the last one before the site stopped building.
  # Only when the save actually moves the post. An archive that already
  # holds two posts at one address is exactly the archive somebody is
  # trying to repair, and refusing the edit that would repair it -- while
  # claiming it would overwrite a file it does not write to -- left them
  # with the CLI unable to fix what the CLI had let happen.
  moving = PostAddress.collision_keys(updated, slug: slug) !=
           PostAddress.collision_keys(post, slug: slug) ||
           File.expand_path(new_path) != File.expand_path(path)
  if moving
    taken = AddressGuard.occupant(updated, content_dir: CONTENT_DIR, slug: slug,
                                  except: path, path: new_path)
    refuse('post_exists', t('cli.post_already_exists', slug: slug, path: taken)) if taken
  end

  carried = Array(post['former_slugs']).map(&:to_s)
  updated['former_slugs'] = carried unless carried.empty?
  inherited = Array(post['redirect_from']).map(&:to_s)
  updated['redirect_from'] = inherited unless inherited.empty?
  was = draft?(post) ? nil : PostAddress.vacated_marker(post, slug: slug)
  now = draft?(updated) ? nil : PostAddress.vacated_marker(updated, slug: slug)
  PostAddress.spend_vacated(updated, was == now ? nil : was, slug: slug)
  updated['unpublished_from'] = post['unpublished_from'] if post['unpublished_from']
  updated['mastodon_url'] = post['mastodon_url'] if post['mastodon_url']
  updated['bluesky_url'] = post['bluesky_url'] if post['bluesky_url']
  updated['bluesky_uri'] = post['bluesky_uri'] if post['bluesky_uri']
  updated['created_at'] = post['created_at'] if post['created_at']
  updated['draft_token'] = post['draft_token'] if post['draft_token']
  updated['scheduled'] = true if post['scheduled']
  # The receipt is deliberately never written into the markdown the editor
  # sees (FILE_ONLY_FRONTMATTER_KEYS), so this line is the only way it can
  # survive an edit -- without it an edit at the desk dropped the one
  # identity a phone-written post has (PostWriter.receipts). Until 1.11 it
  # also swept the answer the /write/ page was still polling for.
  # A post edited from the phone carries the receipt of THAT send, so a
  # retry of it is recognised; anything else keeps the one it has.
  fresh = receipt.to_s.strip
  refuse('bad_receipt', t('cli.receipt_shape')) unless fresh.empty? || PathSafety.hex_token?(fresh)
  if !fresh.empty?
    updated['receipt'] = fresh
  elsif post['receipt']
    updated['receipt'] = post['receipt']
  end
  # And everything else the editor never showed is the post's to keep. The
  # save rebuilt the post from a list of what to carry, so whatever the
  # list had not heard of was dropped: every translation of a post went
  # with one edit of its original, taking the translated pages off the site
  # (blogsh.app, 26. 9. 2026), and a scheduled post lost the date a
  # cancelled plan gives back. Kept by default now, so the next new key is
  # kept too; the editor decides only what it shows.
  post.each { |key, value| updated[key] = value unless updated.key?(key) || EDIT_DECIDES.include?(key) }
  # The translations move with the post, and in their languages the other
  # posts' addresses are their own translated ones: a year change or
  # `type: page` could land a translation on an address another post
  # already has there, and the next build stopped on two posts at one
  # address. translate refuses the same clash; so does the edit, before
  # anything is moved (review of the carry-all, 27. 9. 2026).
  if moving
    clash = translated_address_clash(updated)
    abort t('cli.edit_translation_address_taken', address: clash[:address], slug: clash[:slug]) if clash
  end

  # Before ANY of the moving, copying and pruning below: if the file changed
  # under the editor -- the scheduled-publish cron runs every 15 minutes --
  # this save would overwrite whatever changed it. Refusing is the only safe
  # answer; the two versions can't be merged without guessing which state
  # and which mastodon_url is the real one. It has to happen here rather
  # than next to the write, because by then media has already been copied
  # and unreferenced files deleted, and "nothing was saved" would be a lie.
  # The text isn't lost either way: the editor buffer holds it and the
  # notice armed at edit time says where.
  if !File.exist?(path) || File.read(path, encoding: 'utf-8') != original_raw
    refuse('changed', t('cli.post_changed_while_editing', slug: slug))
  end

  # The one place a post's TEXT is replaced by a person, so the one place
  # the previous text is worth keeping. Field-only writes elsewhere
  # (pinning, announcing, scheduling) deliberately make no version: a
  # history of pin toggles would bury the one entry anybody ever wants.
  #
  # Kept BEFORE the relocation below, and keyed on the old path on
  # purpose: relocate_media moves the whole versions directory across a
  # year change, so a copy kept there first travels with the rest --
  # kept after the move, it would strand in the year the post just left.
  PostVersions.keep(path, content_dir: CONTENT_DIR)

  # Media move first, replacement JSON second, old JSON last. The old
  # order deleted the post's only file and *then* moved its media -- so a
  # date edit into a year with no media.nosync/<year>/ yet (the mv raises
  # ENOENT there) destroyed the post: nothing in trash, nothing in the
  # editor's temp file, nothing to restore.
  Publishing.relocate_media(slug, year, new_year) if new_dir != File.dirname(path)

  FileUtils.mkdir_p(new_media_dir) if media_files.any?
  media_files.each do |src, filename|
    # Through PostWriter, not a bare cp: this is where a photograph
    # attached during an edit loses the coordinates it was taken at.
    # `replace: true` keeps what this path has always done -- a file
    # attached under a name already in the folder replaces it.
    PostWriter.copy_media_file(src, File.join(new_media_dir, filename), replace: true)
  end

  # Not just images: a video's file lives in the same directory, and some
  # imported blocks additionally carry a poster for it. If those weren't
  # counted here, cleanup would delete them after editing and the page
  # would be left with a link to a nonexistent file.
  #
  # The ORIGINAL post's posters are read as well as the new blocks'. Since
  # restore_posters the two normally agree, but not always: a video whose
  # block has no markdown form at all (an import with no youtube_id and an
  # empty embed_html) is dropped by the round-trip, and its poster with it.
  # Keeping the file in that case is deliberate -- the author confirmed
  # losing the block, not deleting a file they can't name in markdown, and
  # a restore from trash would otherwise come back without its image.
  # And every file a translation shows: a translation shares the post's
  # media folder, so a picture the original stopped showing can still be on
  # the translated page -- pruned, it left that page with a 404 (review of
  # the carry-all, 27. 9. 2026).
  translated = Hash(updated['translations']).values.flat_map { |one| Array(one.is_a?(Hash) ? one['content'] : nil) }
  keep = ((blocks + translated).flat_map { |b| [b.dig('media', 0, 'url'), b.dig('poster', 0, 'url')] } +
          post['content'].map { |b| b.dig('poster', 0, 'url') }).compact.to_set

  # The post first, its unreferenced media second. Pruning ahead of the
  # write meant a failure in between left a post that still names files
  # that are already gone; this order can at worst leave a file nothing
  # references, which the next save collects.
  AtomicWrite.write_json(new_path, updated)
  if Dir.exist?(new_media_dir)
    Dir.children(new_media_dir).each do |f|
      File.delete(File.join(new_media_dir, f)) unless keep.include?(f)
    end
  end
  discard_editor_buffer if interactive
  if File.expand_path(new_path) != File.expand_path(path)
    File.delete(path)
    Publishing.move_announcement(path, new_path)
  end
  # A bare name the post already has means the file the post has: that is
  # what lets a second save find its pictures. So a NEW file sent under
  # such a name -- the natural way to try to replace a picture -- was not
  # looked at, the answer was a success with no word about it, and the
  # file lay in incoming/ to be met again by the next save that names it.
  # Said, and where nobody is at a keyboard the file is tidied with the
  # rest of what this text named.
  brought = media_files.keys.map { |source| File.expand_path(source.to_s) }
  shadowed = []
  each_media_entry(updated['content']) do |entry|
    name = entry['url'].to_s
    waiting = File.join(INCOMING_DIR, name)
    next if name.empty? || File.basename(name) != name || !File.file?(waiting) || brought.include?(File.expand_path(waiting))

    shadowed << waiting
  end
  shadowed.uniq.each { |waiting| warn t('cli.edit_incoming_name_taken', file: File.basename(waiting)) }
  # Housekeeping only, and it runs last on purpose: an incoming/ the CLI
  # user can't unlink in must not be able to abort a save that already
  # succeeded.
  cleanup_incoming(media_files, heic_consumed + consume + (interactive ? [] : shadowed.uniq))
  [new_path, updated]
end

# Confirm-by-typing-slug + move to trash, shared by the standalone
# `delete` command and the [x] choice in draft_decision_loop. Returns
# true on an actual delete, false when the user cancelled -- callers
# decide separately whether/how to rebuild (the two call sites want
# different rebuild behavior, see cmd_delete vs draft_decision_loop).
# Takes the announcement down on whichever network carries it, and says
# for each whether it is really gone. Shared by unpublish and delete
# because they owe the same thing: a page that stops existing must not
# leave a public post pointing at it. The caller decides what to do with
# a failure -- both keep the address so it can be retried, rather than
# forgetting an announcement that is still out there.
def retract_announcements(post)
  toot_gone = true
  if post['mastodon_url']
    puts t('cli.deleting_toot', url: post['mastodon_url'])
    toot_gone = MastodonPoster.delete(post['mastodon_url'])
    warn t('cli.delete_toot_failed') unless toot_gone
  end

  skeet_gone = true
  if post['bluesky_uri']
    puts t('cli.deleting_bluesky', url: post['bluesky_url'])
    skeet_gone = BlueskyPoster.delete(post['bluesky_uri'])
    warn t('cli.delete_bluesky_failed') unless skeet_gone
  end

  [toot_gone, skeet_gone]
end

# `confirmed:` is `delete --yes`: the slug typed before the command ran.
# Returns the trash directory, or false when the person declined.
def delete_post(slug, path: nil, confirmed: false)
  path ||= find_post_path(slug)
  abort t('cli.post_not_found', slug: slug) unless path

  post = JSON.parse(File.read(path, encoding: 'utf-8'))
  unless confirmed
    text = post['content'].find { |b| b['type'] == 'text' }
    puts "#{post['date']}  #{post['title'] || text&.fetch('text', '')&.slice(0, 60)}"
    # Said BEFORE the confirmation, not after it: deleting the post takes
    # the announcement down with it, and that part cannot be undone by
    # `restore` -- the thread and whatever was said under it are gone for
    # good. One confirmation is enough, as long as it is an informed one.
    announced = [post['mastodon_url'], post['bluesky_url']].compact
    puts t('cli.delete_takes_announcement', url: announced.first) unless announced.empty?
    print t('cli.confirm_delete', slug: slug)
    confirmation = $stdin.gets&.strip
    unless confirmation == slug
      puts t('cli.cancelled')
      puts
      return false
    end
  end

  year = File.basename(File.dirname(path))
  media_dir = File.join(MEDIA_DIR, year, slug)

  # No git, no backup elsewhere -- deleted posts go to trash/<year>/<slug>/
  # instead of straight away, so a mistake can be undone via `restore`.
  # Deleting the same year+slug a second time overwrites that version in
  # trash; trash only ever holds the most recent deletion of each post.
  #
  # Keyed by year AND slug, because content is: the same slug in two years
  # is two posts (backdating makes that ordinary), and a trash keyed by
  # slug alone made deleting the older one destroy the newer one's trashed
  # copy AND its whole media directory -- the undo for a deliberate delete,
  # gone without a word.
  # The page is about to stop existing, so the announcement pointing at it
  # has to go too -- the same tidying up unpublish has always done. Left
  # behind, it stayed public and linked to a 404 the moment the next build
  # pruned the page, with nothing anywhere to say so.
  toot_gone, skeet_gone = retract_announcements(post)

  trash_dir = File.join(TRASH_DIR, year, slug)
  # The media `check --repair` set aside for this post live in
  # trash/<year>/<slug>/media/ -- the same directory this delete is about to
  # clear for itself. Wiping it took files the repair pass had promised were
  # restorable, without a word. They are kept aside and merged back below.
  # Kept inside the trash, not in TMPDIR: a move across devices copies, and
  # a temporary directory that fills up or is cleared mid-run takes files
  # the repair pass promised were restorable.
  kept_media = nil
  if Dir.exist?(File.join(trash_dir, 'media'))
    kept_media = File.join(TRASH_DIR, ".keep-#{slug}-#{Process.pid}")
    FileUtils.mkdir_p(kept_media)
  end
  FileUtils.mv(PathGlob.under(trash_dir, 'media', '*'), kept_media) if kept_media
  FileUtils.rm_rf(trash_dir)
  FileUtils.mkdir_p(trash_dir)
  # The post's earlier drafts go with it. Left behind they would be an
  # orphan directory nothing points at, and a restore would bring the post
  # back with amnesia -- the one thing `restore` exists to prevent.
  PostVersions.move(slug, year, from_content_dir: CONTENT_DIR,
                    to_dir: File.join(trash_dir, 'versions'))
  # Written rather than moved, because the copy that goes to trash must
  # not keep an address that no longer resolves: a restored post would
  # carry a dead announcement and `toot` would refuse to send a new one,
  # seeing a post that already has one. An address whose deletion FAILED
  # is kept, so it can still be retried by hand.
  trashed = post.dup
  trashed.delete('mastodon_url') if toot_gone
  if skeet_gone
    trashed.delete('bluesky_url')
    trashed.delete('bluesky_uri')
  end
  File.write(File.join(trash_dir, 'post.json'), JSON.pretty_generate(trashed))
  File.delete(path)
  # A deleted post owes no toot: settled here, its line is not left to be
  # read by doctor as a post renamed before its announcement went out.
  Publishing.settle_announcement(path)
  FileUtils.mv(media_dir, File.join(trash_dir, 'media')) if Dir.exist?(media_dir)
  # ...and back in with them, beside the post's own media rather than
  # instead of it: a name already taken keeps both copies.
  if kept_media
    FileUtils.mkdir_p(File.join(trash_dir, 'media'))
    Dir.children(kept_media).each do |name|
      target = File.join(trash_dir, 'media', name)
      target = "#{target}.#{Time.now.strftime('%Y%m%d%H%M%S')}" if File.exist?(target)
      FileUtils.mv(File.join(kept_media, name), target)
    end
    FileUtils.remove_entry(kept_media)
  end

  puts t('cli.deleted_label', slug: slug, path: trash_dir)
  trash_dir
end

def cmd_delete(slug)
  return unless delete_post(slug)

  maybe_rebuild
end

# The reverse of cmd_delete: moves the post and its media back into place,
# based on the year in the post's date. Won't overwrite an existing post
# with the same slug -- that conflict (a new post was created under the same
# slug after the old one was deleted) has to be resolved by hand.
# Every trashed copy of a slug: the year-keyed ones, plus a flat
# trash/<slug>/ left over from an installation that deleted a post before
# the trash grew years. Both are restorable -- an upgrade must not strand
# somebody's undo.
def trashed_paths(slug)
  (PathGlob.under(TRASH_DIR, '*', PathGlob.literal(slug), 'post.json') +
   [File.join(TRASH_DIR, slug, 'post.json')]).select { |f| File.file?(f) && PathGlob.named?(File.dirname(f), slug) }.uniq.sort
  .then { |found| NAMED_YEARS[slug] ? found.select { |f| trashed_year(f) == NAMED_YEARS[slug] } : found }
end

# The year of a trashed post: its folder, or its date where a flat
# trash/<slug>/ has no year folder to say it.
def trashed_year(json)
  folder = File.dirname(File.dirname(json))
  return File.basename(folder) unless File.expand_path(folder) == File.expand_path(TRASH_DIR)

  post_summary(json)&.fetch(:date, nil).to_s[/\d{4}/]
end

# Mirrors pick_among_years, over what is in the trash rather than what is
# published: a number picks, anything else cancels.
def pick_among_trashed(slug, paths)
  readable = paths.filter_map { |f| (summary = post_summary(f)) && [f, summary] }
  abort t('cli.nothing_in_trash', slug: slug) if readable.empty?

  if readable.size == 1 && paths.size > 1
    warn t('cli.ambiguous_one_readable', slug: slug)
    return readable.first.first
  end

  paths = readable.map(&:first)
  rows = readable.map { |(_, summary)| summary_row(summary) }
  question = t('cli.ambiguous_slug', slug: slug, count: paths.size)

  if Tui.interactive?
    # The question goes INTO the frame. Printed above it, as it used to be,
    # the frame would paint straight over it.
    choice = Tui.menu(rows, header: [question, ''],
                            hint: t('cli.menu_hint_plain', count: [rows.size, 9].min))
    cancel_pick! if choice.nil?
    puts
    return paths[choice]
  end

  puts question

  rows.each_with_index { |row, i| puts "#{i + 1}) #{row}" }
  puts
  print t('cli.enter_number')
  input = $stdin.gets&.strip.to_s
  puts
  abort t('cli.cancelled_empty') unless input =~ /\A\d+\z/ && (1..paths.size).cover?(input.to_i)
  paths[input.to_i - 1]
end

# Media the repair pass set aside for a post that still exists: there is no
# post.json to bring back, only files. `check --repair` promises the trash
# is somewhere restore can reach, and this is the half that makes it true.
def trashed_media_dirs(slug)
  PathGlob.under(TRASH_DIR, '*', PathGlob.literal(slug), 'media').select { |d| File.directory?(d) && PathGlob.named?(File.dirname(d), slug) }.sort
  .then { |found| NAMED_YEARS[slug] ? found.select { |d| File.basename(File.dirname(File.dirname(d))) == NAMED_YEARS[slug] } : found }
end

# Files a filesystem leaves behind rather than files anybody wrote. Kept out
# of a restore because returning them is noise, and kept out of the "still
# in the trash" warning for the same reason.
SYSTEM_CRUFT = /\A(?:\.DS_Store\z|\._|Thumbs\.db\z|desktop\.ini\z)/i

def restore_media(slug, dirs)
  dir = dirs.first
  if dirs.size > 1
    # The same rule as everywhere else in this file: never guess between
    # two years, show both and ask.
    dirs.each_with_index do |candidate, i|
      # SYSTEM_CRUFT, the same filter the restore itself uses. This is the
      # number a person reads while choosing which trashed year to bring
      # back, so counting by a rule the restore no longer follows offered
      # "(0 file(s))" for a directory holding two pictures -- and then
      # restored both of them.
      count = Dir.children(candidate).reject { |f| SYSTEM_CRUFT.match?(f) }.size
      puts format('%2d.  %s  (%s)', i + 1, candidate.sub("#{ROOT}/", ''),
                  t('cli.restore_media_count', count: count))
    end
    answer = Tui.plain_line(t('cli.restore_media_pick'))
    index = Integer(answer, exception: false)
    return unless index&.between?(1, dirs.size)

    dir = dirs[index - 1]
  end

  year = File.basename(File.dirname(File.dirname(dir)))
  target = File.join(MEDIA_DIR, year, slug)
  FileUtils.mkdir_p(target)
  returned = []
  kept = []
  # Everything the trash holds, not everything whose name looks ordinary.
  # This used to skip every dotfile, which was aimed at .DS_Store and hit
  # real media with it: a picture called ".hidden.jpg" stayed in the trash,
  # was not counted, was not named among the kept, and the line below then
  # reported a number that did not describe what had happened. Restoring
  # something and saying nothing about the rest is the one thing a restore
  # must not do.
  Dir.children(dir).reject { |f| SYSTEM_CRUFT.match?(f) }.sort.each do |name|
    destination = File.join(target, name)
    # Never over the top of a file that is there now: the archive it would
    # replace is the one thing this command exists to protect.
    if File.exist?(destination)
      kept << name
      next
    end

    FileUtils.mv(File.join(dir, name), destination)
    returned << name
  end
  FileUtils.rmdir(dir) if Dir.children(dir).empty?
  FileUtils.rmdir(File.dirname(dir)) if Dir.exist?(File.dirname(dir)) && Dir.children(File.dirname(dir)).empty?

  # What is still in the trash after all that -- system cruft aside, since
  # nobody put it there on purpose and nobody wants it back.
  left = Dir.children(dir).reject { |f| SYSTEM_CRUFT.match?(f) }.sort if Dir.exist?(dir)

  puts t('cli.restored_media', count: returned.size, path: target.sub("#{ROOT}/", ''))
  warn t('cli.restore_media_left', files: (left - kept).join(', ')) if left && !(left - kept).empty?
  warn t('cli.restore_media_kept', files: kept.join(', ')) unless kept.empty?
end

def cmd_restore(slug)
  found = trashed_paths(slug)
  if found.empty?
    # A post that was never deleted can still have files waiting here --
    # what `check --repair` set aside. Restoring those is not restoring a
    # post, so it is asked and reported separately.
    media = trashed_media_dirs(slug)
    return restore_media(slug, media) unless media.empty?
  end
  abort t('cli.nothing_in_trash', slug: slug) if found.empty?

  # Two years of the same slug can sit in the trash at once now, so the
  # same rule as everywhere else applies: never guess, show both and ask.
  trash_json = found.size == 1 ? found.first : pick_among_trashed(slug, found)
  new_path = restore_post(slug, trash_json)
  post = JSON.parse(File.read(new_path, encoding: 'utf-8'))

  if draft?(post)
    unless rebuild_and_deploy(t('cli.updating_preview'))
      warn t('cli.draft_saved_preview_pending', slug: slug)
      warn ''
      return
    end
    draft_decision_loop(slug, path: new_path)
  else
    maybe_rebuild
  end
end

# The move out of the trash itself, shared with `restore --json`: post,
# media and history back where they were. Returns the post's new path.
def restore_post(slug, trash_json)
  trash_dir = File.dirname(trash_json)

  post = JSON.parse(File.read(trash_json, encoding: 'utf-8'))
  year = post_time!(post).year.to_s
  new_dir = File.join(CONTENT_DIR, year)
  new_path = File.join(new_dir, "#{slug}.json")
  taken = AddressGuard.occupant(post, content_dir: CONTENT_DIR, slug: slug, path: new_path)
  abort t('cli.post_already_exists', slug: slug, path: taken) if taken

  others = years_holding(slug) - [year]
  warn t('cli.restored_slug_shared', slug: slug, years: others.join(', ')) if others.any?

  FileUtils.mkdir_p(new_dir)
  FileUtils.mv(trash_json, new_path)

  trash_media = File.join(trash_dir, 'media')
  if Dir.exist?(trash_media)
    # move_media_dir, not a bare mv: with an orphan media directory already
    # at the target (a post deleted and re-created under the same slug),
    # mv puts the restored one INSIDE it -- media.nosync/2026/slug/slug/ --
    # and every image in the restored post is a broken link. That is the
    # exact nesting move_media_dir exists to prevent.
    PostWriter.move_media_dir(trash_media, File.join(MEDIA_DIR, year, slug))
  end
  # ...and the history comes back with it, so a restored post can still be
  # walked back to what it said before its last edit. The destination is
  # cleared even when the trash carries no versions -- an orphaned history
  # left there by an older deletion belongs to nobody, and a restored post
  # must not inherit it as its own past.
  trash_versions = File.join(trash_dir, 'versions')
  FileUtils.rm_rf(File.join(PostVersions.versions_root(CONTENT_DIR), year, slug))
  if Dir.exist?(trash_versions)
    FileUtils.mkdir_p(File.join(PostVersions.versions_root(CONTENT_DIR), year))
    FileUtils.mv(trash_versions, File.join(PostVersions.versions_root(CONTENT_DIR), year, slug))
  end
  FileUtils.rm_rf(trash_dir)

  puts t('cli.restored_label', path: new_path)
  new_path
end

# One post file -> the summary row that `list` and the pick_*_interactively
# menus work with. Shared by the content and trash listings -- the two only
# differ in where they glob.
# Returns nil for a file that can't be read as a post, after naming it.
# One truncated JSON used to make every listing and every picker die with
# a JSON::ParserError that named no file -- so the commands you would
# reach for to find the bad post were exactly the ones that stopped
# working. Skipping it keeps the rest of the archive usable; the build
# still refuses to run until it's dealt with.
def summary_year(file)
  folder = File.basename(file) == 'post.json' ? File.dirname(File.dirname(file)) : File.dirname(file)
  year = File.basename(folder)
  year.match?(/\A\d{4}\z/) ? year : nil
end

def post_summary(file)
  post = JSON.parse(File.read(file, encoding: 'utf-8'))
  # Valid JSON of the wrong shape is as unusable as unparseable JSON, and
  # left to itself it crashes further along with no file named.
  raise JSON::ParserError, "not a post object (#{post.class})" unless post.is_a?(Hash)

  post_summary_of(post, file)
rescue JSON::ParserError, SystemCallError => e
  warn t('cli.unreadable_post', path: file, error: e.message.lines.first.to_s.strip[0, 100])
  nil
end

# The row itself, from a post already read -- the search index keeps one
# per post beside its words (lib/search_index.rb), so a search does not
# read the archive twice.
def post_summary_of(post, file)
  { slug: post['slug'], date: post['date'], title: post['title'],
    type: ContentType.dominant(post), tags: post['tags'] || [],
    state: post['state'] || PUBLISHED, scheduled: post['scheduled'],
    # Carried so the properties screen can offer the series a site
    # already has, instead of asking somebody to spell one again -- which
    # is how an archive grows two series that differ by a capital letter.
    series: post['series'],
    pinned: truthy_frontmatter?(post['pinned']),
    # The year of the file, for a caller that reads `list --json`: the
    # same slug can live in two years, and a program picking one of them
    # has nothing else to tell them apart by. A trashed post sits one
    # level deeper (trash/<year>/<slug>/post.json); a flat trash/<slug>/
    # from before the trash grew years has no year to give.
    year: summary_year(file) }
end

# `list` is the plain-text face for pipes and scripts, and keeps the
# English marks a script may grep for; the screens -- pickers, browse --
# say them in the site's language (second trial, 25. 9. 2026: [DRAFT] in
# the middle of a Czech screen).
def state_marker(post, localized: false)
  word = ->(key, english) { localized ? t("cli.mark_#{key}") : english }
  # Pin rides alongside the state, not instead of it: a pinned draft
  # (the pin survives unpublish) has to show both, or the list would be
  # the one place that can't answer "which post is pinned?" -- the exact
  # question that sends someone here.
  marks = []
  if post[:scheduled]
    marks << Tui.paint(word.call('scheduled', '[SCHEDULED]'), :cyan)
  elsif post[:state] == DRAFT
    marks << Tui.paint(word.call('draft', '[DRAFT]'), :yellow)
  end
  marks << Tui.paint(word.call('pinned', '[PINNED]'), :green) if post[:pinned]
  marks.empty? ? '' : "  #{marks.join(' ')}"
end

# A plain draft shows no date, the same rule the properties dialog
# follows: a draft's time is set by publishing or scheduling, so the
# timestamp in its JSON is bookkeeping, not a fact about the post. Dashes
# rather than blanks, so the column still lines up and reads as
# deliberately empty. A scheduled draft does have a time -- schedule gave
# it one -- and keeps showing it.
def row_date(post)
  return '----------' if post[:state] == DRAFT && !post[:scheduled]

  Time.parse(post[:date]).strftime('%Y-%m-%d')
rescue ArgumentError, TypeError
  # A date nothing can parse must not cost the list its whole screen.
  '----------'
end

def summary_row(post, localized: true)
  "#{row_date(post)}  [#{post[:type]}]#{state_marker(post, localized: localized)}  #{post[:slug]}  #{post[:title]}"
end

def load_posts_summary
  PathGlob.under(CONTENT_DIR, '*', '*.json').filter_map { |f| post_summary(f) }
end

# `./blog.sh drafts [--json] [<slug>]` -- the drafts, each with what the
# phone needs to edit it: the text as `edit` would open it (pictures by
# bare name, see edit_markdown_for), the media it has, where its preview
# lives -- the build copies a draft's media next to that hidden page, so
# the phone shows them from there instead of fetching them over SSH --
# and the digest that `base:` hands back, so a draft that changed in the
# meantime is refused instead of overwritten (edit_from_file).
#
# The texts are handed out up to a budget, newest first; a draft past it
# comes without its text, and the phone asks for that one by name. Every
# draft is LISTED either way. The budget was set while the texts travelled
# back inside an address (the shortcut opened /write/#b=<base64>, gone in
# 1.11); it stays because the apps read the answer in this shape.
DRAFTS_TEXT_BUDGET = 48_000

# What a reader would call the post: its own title, a link block's, or its
# opening words -- the rule the build titles pages by.
def post_name_for(post)
  return post['title'].to_s unless post['title'].to_s.strip.empty?

  block = PostText.link_title_block(post)
  return block['title'].to_s if block

  name, = PostText.name_and_rest(post.merge('title' => nil))
  name || post['slug'].to_s
end

# Why the phone cannot edit a draft, or nil when it can. Asked of the very
# text it would be handed: read back through the untrusted parser, every
# picture has to be in the draft's own media, and nothing may be lost
# that markdown has no words for -- the phone cannot answer the question
# `edit` asks about that, so it is never offered such a draft.
def draft_problem(post, text, media_dir)
  meta, body = MarkdownParser.parse_frontmatter(text)
  blocks, _files, missing = MarkdownParser.parse_body(body, media_dir, incoming_dir: nil, confined: true)
  return 'missing_media' if missing.any?

  card = link_card_from_frontmatter(meta)
  blocks.unshift(card) if card
  # The same question the save asks (unwritable_content), so a post is
  # marked uneditable exactly when its save would be refused.
  edit_content_loss(post, keep_untouched_blocks(blocks, post['content'], {}, media_dir), card).any? ? 'content_lost' : nil
rescue MarkdownParser::Rejected, MarkdownParser::ConfinedPath, SystemExit
  'unreadable'
end

def draft_entry(path, with_text:)
  raw = File.read(path, encoding: 'utf-8')
  post = JSON.parse(raw)
  slug = post['slug'].to_s
  media_dir = File.join(MEDIA_DIR, File.basename(File.dirname(path)), slug)
  text = edit_markdown_for(post, nil)
  problem = draft_problem(post, text, media_dir)
  media = Dir.exist?(media_dir) ? Dir.children(media_dir).reject { |f| f.start_with?('.') }.sort : []
  {
    'slug' => slug,
    'year' => File.basename(File.dirname(path)),
    'title' => post_name_for(post),
    'date' => post_time!(post).iso8601,
    'scheduled' => post['scheduled'] == true,
    'editable' => problem.nil?,
    'problem' => problem,
    'text' => with_text ? text : nil,
    'media' => media,
    'preview' => PostAddress.path(post),
    'base' => Digest::SHA256.hexdigest(raw)
  }
end

# `edit <slug> --json`: one post, any state, with what a program needs to
# edit its text elsewhere -- the same entry `drafts --json` hands out for
# a draft, for a published post too. The text comes back through `add` of
# a file saying `edits: <slug>` and `base: <digest>` (edit_from_file).
def cmd_edit_json(slug)
  answer_json do
    path, = post_for_json(slug)
    { 'ok' => true, 'post' => draft_entry(path, with_text: true) }
  end
end

def cmd_drafts(json:, slug: nil)
  JSON_REFUSALS[:enabled] = json
  paths = PathGlob.under(CONTENT_DIR, '*', '*.json').select do |f|
    post = JSON.parse(File.read(f, encoding: 'utf-8'))
    post.is_a?(Hash) && draft?(post)
  rescue JSON::ParserError, SystemCallError
    false
  end
  if slug
    paths.select! { |f| File.basename(f, '.json') == slug }
    paths = in_named_year(slug, paths)
    # A reading, so the sentence is about a draft that is not there --
    # not "nothing was written", which is what a failed SAVE says.
    refuse('not_found', t('cli.draft_not_found', slug: slug)) if paths.empty?
  end
  # `omitted` on every entry, false where the text is there: a key that
  # is only sometimes present is one a reader has to guess the absence of.
  entries = paths.map { |f| draft_entry(f, with_text: true).merge('omitted' => false) }
                 .sort_by { |e| e['date'] }.reverse
  unless slug
    spent = 0
    entries.each do |e|
      next unless e['text']

      if spent + e['text'].bytesize > DRAFTS_TEXT_BUDGET
        e['text'] = nil
        e['omitted'] = true
      else
        spent += e['text'].bytesize
      end
    end
  end
  if json
    puts JSON.pretty_generate('ok' => true, 'drafts' => entries)
    return
  end
  if entries.empty?
    puts t('cli.drafts_none')
    return
  end
  entries.each do |e|
    marks = []
    marks << t('cli.mark_scheduled') if e['scheduled']
    marks << t("cli.drafts_problem_#{e['problem']}") if e['problem']
    line = "#{e['date'][0, 10]}  #{e['slug']}  #{e['title'].to_s.gsub(/\s+/, ' ')[0, 60]}"
    puts marks.empty? ? line : "#{line}  #{Tui.paint(marks.join(' · '), :yellow)}"
  end
rescue Refused => e
  puts JSON.generate({ 'ok' => false, 'error' => e.code, 'message' => e.message }.merge(e.data))
  exit 0
end

# --- answers for a program (--json) ---------------------------------------
#
# `list --json`, `props <slug> --json` and `queue --json`: the three
# screens somebody reads BEFORE acting, as data. A program that cannot
# press a key in a dialog -- a phone app, a script -- reads these and then
# calls the command whose answer it wants. The promise is the one `add
# --json` makes: one object on standard output, every key always present,
# a refusal as an object with "ok":false and a zero exit -- a caller that
# has to test for a missing key is a caller writing its own parser.

# `search` says the query back (nil when there was none): an engine from
# before the flag ignores it and answers with the whole archive, and the
# key is how a program tells "everything matched" from "nobody searched".
# `match` is the line that says why a row is in the results, the one the
# screen shows under the cursor; nil when the hit is in the title or a tag.
def list_as_json(posts, search: nil)
  rows = posts.map do |p|
    { 'slug' => p[:slug], 'year' => p[:year], 'date' => p[:date], 'title' => p[:title],
      'type' => p[:type], 'tags' => p[:tags], 'state' => p[:state],
      'scheduled' => p[:scheduled] == true, 'series' => p[:series], 'pinned' => p[:pinned],
      'match' => p[:match] }
  end
  puts JSON.pretty_generate('ok' => true, 'posts' => rows, 'count' => rows.size,
                            'drafts' => posts.count { |p| p[:state] == DRAFT }, 'search' => search)
end

# The properties screen as data, with the keys it would offer named as
# actions -- so a program learns what applies to THIS post (a scheduled
# draft can be unscheduled, a published post on a site with a network can
# be announced) without re-deriving the rules of the screen.
def props_as_json(slug)
  path = find_post_path(slug, ask: false)
  refuse('not_found', t('cli.post_not_found', slug: slug).strip) unless path

  post = JSON.parse(File.read(path, encoding: 'utf-8'))
  year = File.basename(File.dirname(path))
  draft = draft?(post)
  network = SiteConfig.comment_network
  announced = Publishing.announcement_url(post)
  # The same ladder props_frame_lines climbs, as a word instead of a
  # sentence: what the screen SAYS about the announcement is translated,
  # what a program needs is which of the six cases it is.
  announces = if announced then 'announced'
              elsif network.nil? then 'nowhere'
              elsif Publishing.unlisted?(post) then 'never_unlisted'
              elsif !Publishing.announces? then 'no_secret'
              elsif draft then 'on_publish'
              else 'not_announced'
              end
  actions = if draft
              %w[publish schedule properties rename delete] + (post['scheduled'] ? %w[unschedule] : [])
            else
              %w[unpublish pin properties rename addresses delete] + (network ? %w[announce] : [])
            end
  actions << 'versions' unless PostVersions.list(slug, year, content_dir: CONTENT_DIR).empty?
  own = SiteConfig.get('site', 'lang', default: 'en').to_s
  {
    'ok' => true,
    'slug' => post['slug'], 'year' => year, 'path' => path,
    'title' => post_name_for(post),
    'state' => post['state'] || PUBLISHED,
    'scheduled' => post['scheduled'] == true,
    # A plain draft has no time -- the screen shows none, for the reason
    # row_date gives -- so the answer says so rather than handing out the
    # bookkeeping timestamp as if it meant something.
    'date' => draft && !post['scheduled'] ? nil : post_time!(post).iso8601,
    'url' => if draft then props_preview_url(post)
             elsif SITE_BASE_URL.to_s.empty? then ''
             else published_url(post['slug'], post_time!(post).year, page: PostAddress.page?(post))
             end,
    'address' => PostAddress.path(post),
    'type' => ContentType.dominant(post),
    # The [e] rows a program sets: the type the post says for itself (nil
    # when the content decides), and the two three-state flags in the
    # words --set takes back.
    'type_set' => post['type'].to_s.empty? ? nil : post['type'].to_s,
    'hero' => if post.key?('hero') then truthy_frontmatter?(post['hero']) ? 'yes' : 'no' else 'default' end,
    'toc' => if post['toc'].nil? then 'default' else truthy_frontmatter?(post['toc']) ? 'yes' : 'no' end,
    'tags' => post['tags'] || [],
    'series' => post['series'].to_s.strip.empty? ? nil : post['series'].to_s,
    'series_part' => post['series_part'].to_s.empty? ? nil : post['series_part'].to_s,
    'pinned' => truthy_frontmatter?(post['pinned']),
    'unlisted' => Publishing.unlisted?(post),
    # allow_partial: whether the site lets a post out without the words of
    # every language (publishing.allow_partial) -- so a program knows not
    # to ask what the engine is not going to ask either.
    'languages' => { 'own' => own,
                     'others' => other_languages.to_h { |lang| [lang, language_state(post, lang).to_s] },
                     'allow_partial' => partial_allowed? },
    'announced' => announced,
    'announces' => announces,
    # Which network [t] would announce on, so a program knows whether to
    # call toot or bluesky -- and the slot the schedule dialog would offer
    # a plain draft, so it can offer the same.
    'network' => network&.to_s,
    'slot' => draft && !post['scheduled'] ? next_publish_slot(path)&.iso8601 : nil,
    'addresses' => address_entries(post).map { |kind, value| { 'kind' => kind, 'value' => value } },
    'actions' => actions
  }
end

# One command's answer as an object. The block returns it; a Refused is
# printed as the refusal object; and an abort reached INSIDE the engine --
# prose meant for a terminal, from a guard that predates --json -- is
# printed as one too, under the code the caller names, so the promise of
# an object and a zero exit holds whichever guard spoke. (abort's message
# has already gone to stderr by then, which the receiver throws away.)
#
# writes: the command changes a post, and then all of it -- the reading of
# the post, the questions asked of it, the write and the rebuild that may
# follow -- is one turn under the lock every writer of the archive takes
# (as_the_one_writer). The label is what a held lock says it is held for.
def answer_json(abort_code = 'refused', writes: nil)
  JSON_REFUSALS[:enabled] = true
  puts JSON.pretty_generate(writes ? as_the_one_writer(writes) { yield } : yield)
rescue Refused => e
  puts JSON.generate({ 'ok' => false, 'error' => e.code, 'message' => e.message }.merge(e.data))
  exit 0
rescue SystemExit => e
  raise if e.success?

  puts JSON.generate('ok' => false, 'error' => abort_code, 'message' => e.message.to_s.strip)
  exit 0
end

def cmd_props_json(slug)
  answer_json { props_as_json(slug) }
end

# One writer of a post at a time, whichever command it came by. Each of
# them read the post, asked its questions and wrote the whole file back,
# and only `props --set` did so under a lock -- so a `--set` sent together
# with an unpublish, a rename, a publish or a delete saw both answer ok
# and its change gone with the other one's write, and with a delete the
# post ended up in the trash AND in the archive, written back by the
# `--set` that had read it first (second fleet, 9. 10. 2026). The lock is
# the archive's own, so a build in progress is `busy` to all of them as it
# has been to `--set` and `schedule`; a text sent as a file is not among
# them -- it carries the digest of what it edited and is refused as
# `changed` instead.
def as_the_one_writer(label)
  answer = RunLock.hold(ROOT, label: label, quiet: true) { yield }
  refuse('busy', t('cli.busy_for_program')) if answer == RunLock::BUSY
  answer
end

# The post a program resolves by slug, or the refusal: the two answers
# every action below opens with.
def post_for_json(slug)
  path = find_post_path(slug, ask: false)
  refuse('not_found', t('cli.post_not_found', slug: slug).strip) unless path

  raw = File.read(path, encoding: 'utf-8')
  [path, raw, JSON.parse(raw)]
end

# The address a program is handed for a post in whatever state it is now:
# the draft preview for a draft, the public one for a post that is out --
# and nothing where the site has no base URL, for the reason report_added
# gives (a hostless fragment under a key called url is a lie).
def url_for_json(post)
  return '' if SITE_BASE_URL.to_s.empty?

  draft?(post) ? draft_url(post) : published_url(post['slug'], post_time!(post).year, page: PostAddress.page?(post))
end

# What an action says about the post it acted on: the keys `add --json`
# and `publish --json` answer with, plus whether the site was rebuilt.
# `deploy` is 'skipped' when the caller did not ask for a rebuild (the
# terminal would have asked them; a program says --rebuild or nothing).
def deploy_word(rebuilt)
  if rebuilt.nil? then 'skipped'
  elsif rebuilt then 'done'
  else 'pending'
  end
end

def acted_answer(path, warnings, rebuilt: nil)
  post = JSON.parse(File.read(path, encoding: 'utf-8'))
  {
    'ok' => true,
    'slug' => post['slug'],
    'path' => path,
    'state' => post['state'] || PUBLISHED,
    'scheduled' => post['scheduled'] == true,
    # nil for a plain draft, the rule props_as_json follows.
    'date' => draft?(post) && !post['scheduled'] ? nil : post_time!(post).iso8601,
    'url' => url_for_json(post),
    'deploy' => deploy_word(rebuilt),
    'warnings' => warnings
  }
end

# The terminal asks "rebuild now?" after an action that changes a live
# page (maybe_rebuild); a program says --rebuild. nil means not asked.
def rebuild_if_asked(rebuild, warnings)
  return nil unless rebuild

  deployed, more = quietly(true) { rebuild_and_deploy(t('cli.updating_preview')) }
  warnings.concat(more)
  deployed
end

# `schedule <slug> --at <time> --json`, `--cancel`: the [s] and [n] keys of
# a draft's properties, with the date typed in advance. --compact after
# --cancel is the "shift the posts behind it forward?" question answered
# yes, the way the queue screen asks it.
def schedule_as_json(slug, at:, cancel:, compact:, allow_partial:)
  answer_json(writes: 'schedule') do
    path, raw, post = post_for_json(slug)
    refuse('already_published', t('cli.schedule_only_drafts', slug: slug)) unless draft?(post)
    if cancel
      refuse('not_scheduled', t('cli.schedule_not_scheduled', slug: slug)) unless post['scheduled']
      entries = queue_entries
      index = entries.index { |e| File.expand_path(e[:path]) == File.expand_path(path) }
      rest = index ? entries[(index + 1)..] : []
      freed = post_time!(post)
      done, warnings = quietly(true, keep_stdout: true) { unschedule_post(path, post, slug, raw: raw) }
      refuse('busy', t('cli.busy_for_program')) unless done
      warnings = without_own_report(warnings, 'cli.unscheduled_label')
      # Before compaction: it may move the other post of the same slug into
      # the year this one was named by.
      own = find_post_path(slug, ask: false) || path
      moved = 0
      if compact
        moved, more = quietly(true, keep_stdout: true) { compact_queue(freed, rest) }
        warnings.concat(without_own_report(more, 'cli.queue_compacted'))
      end
      acted_answer(own, warnings).merge('position' => nil, 'compacted' => moved)
    else
      refuse('schedule_needs_at', t('cli.schedule_json_needs_at')) if at.nil?
      # In the SITE's time, whatever zone the moment was said in: an app
      # sends an instant in UTC, and written down as it came the post was
      # dated ...Z -- and filed under UTC's year, which around a New
      # Year's midnight is not the site's. And a day the calendar does not
      # have is refused: Time.parse reads 30 February as 2 March and says
      # nothing.
      # The calendar was asked only of a moment written YYYY-M-D; written
      # any other way Time.parse reads -- 2027/02/30, 30.2.2027, 20270230 --
      # the thirtieth of February went through as the second of March, and
      # a year of five digits founded posts/12027/. So a program says the
      # moment one way, the way the answer says it back: YYYY-MM-DD, a
      # space or a T, HH:MM, seconds and a zone if it likes -- or the time
      # alone, for today, as the dialog takes it.
      time = begin
        said = at.to_s.strip
        # The time is not optional: a day alone went through as its
        # midnight, which the documentation said it would not.
        whole = said.match(/\A(\d{4})-(\d{1,2})-(\d{1,2})[ T]\d{1,2}:\d{2}(?::\d{2}(?:\.\d+)?)?\s*(?:Z|[+-]\d{2}:?\d{2})?\z/i)
        if whole
          Date.valid_date?(*whole.captures.map(&:to_i)) ? Time.parse(said).getlocal : nil
        elsif said.match?(/\A\d{1,2}:\d{2}\z/)
          Time.parse(said)
        end
      rescue ArgumentError, TypeError
        nil
      end
      refuse('bad_date', t('cli.schedule_date_invalid')) if time.nil?
      refuse('not_future', t('cli.schedule_date_not_future')) if time <= Time.now
      refuse_partial!(post, slug, allow_partial, json: true) unless post['scheduled']
      others = scheduled_entries(except: path)
      new_path, warnings = quietly(true, keep_stdout: true) { write_scheduled_date(path, post, time, raw: raw) }
      refuse('busy', t('cli.busy_for_program')) if new_path.nil?
      acted_answer(new_path, warnings).merge('position' => others.count { |entry| entry.first <= time } + 1,
                                             'compacted' => 0)
    end
  end
end

# `unpublish <slug> --yes --json`: the typed slug replaced by the flag.
def unpublish_as_json(slug)
  answer_json(writes: 'unpublish') do
    path, _raw, post = post_for_json(slug)
    refuse('already_draft', t('cli.already_draft', slug: slug, url: draft_url(post))) if draft?(post)
    (_, kept), warnings = quietly(true, keep_stdout: true) { unpublish_post(path, post, slug) }
    # The preview of the draft it has become, the way the terminal rebuilds
    # it before opening the draft dialog -- not asked, because the live
    # page has to come down either way.
    deployed, more = quietly(true) { rebuild_and_deploy(t('cli.updating_preview')) }
    acted_answer(path, warnings + more, rebuilt: deployed).merge('announcement_kept' => kept)
  end
end

# `delete <slug> --yes --json`: into the trash, the slug typed in advance.
# What a run SAID is caught whole, and its last line is usually that it
# worked -- "Deleted (in the trash ...): /abs/path". That is the screen's
# way of answering; a program has the object for it, and the sentence then
# stood among the warnings, where an app shows it to a person as one.
# Told from a warning by how the locale's own sentence begins.
def without_own_report(lines, *keys)
  heads = keys.map { |key| I18n.lookup(key).to_s.split('%{').first.to_s.strip }.reject(&:empty?)
  lines.reject { |line| heads.any? { |head| line.start_with?(head) } }
end

def delete_as_json(slug, rebuild:)
  answer_json(writes: 'delete') do
    path, _raw, = post_for_json(slug)
    year = File.basename(File.dirname(path))
    trash_dir, warnings = quietly(true, keep_stdout: true) { delete_post(slug, path: path, confirmed: true) }
    warnings = without_own_report(warnings, 'cli.deleted_label')
    trashed = JSON.parse(File.read(File.join(trash_dir, 'post.json'), encoding: 'utf-8'))
    deployed = rebuild_if_asked(rebuild, warnings)
    { 'ok' => true, 'slug' => slug, 'year' => year, 'trash' => trash_dir,
      'announcement_kept' => [trashed['mastodon_url'], trashed['bluesky_url']].compact,
      'deploy' => deploy_word(deployed),
      'warnings' => warnings }
  end
end

# `restore --json`: what the trash holds, the rows the picker would offer.
def trash_as_json
  answer_json do
    rows = trash_summary.sort_by { |p| p[:date].to_s }.reverse.map do |p|
      { 'slug' => p[:slug], 'year' => p[:year], 'date' => p[:date], 'title' => p[:title],
        'type' => p[:type], 'tags' => p[:tags] || [], 'state' => p[:state],
        # The media `check --repair` set aside for a post that was never
        # deleted: restorable, but not a post.
        'media_only' => p[:type].nil? }
    end
    { 'ok' => true, 'trash' => rows }
  end
end

# `restore <slug> --json`: back from the trash, as a program would.
def restore_as_json(slug, rebuild:)
  answer_json(writes: 'restore') do
    found = trashed_paths(slug)
    if found.empty?
      refuse('media_only', t('cli.restore_media_json', slug: slug)) unless trashed_media_dirs(slug).empty?
      refuse('not_found', t('cli.nothing_in_trash', slug: slug).strip)
    end
    # As the terminal does (pick_among_trashed): a copy nobody can read is
    # no second candidate -- it can't be restored, and its year is unknown.
    readable = found.select { |f| post_summary(f) }
    # Nothing readable at all used to end in a TypeError and a backtrace
    # where a program reads JSON.
    refuse('unreadable', t('cli.restore_unreadable_json', slug: slug, path: found.first)) if readable.empty?
    skipped = readable.any? && readable.size < found.size
    found = readable if skipped
    if found.size > 1
      refuse('ambiguous_slug', t('cli.ambiguous_slug', slug: slug, count: found.size),
             'years' => found.map { |f| trashed_year(f) })
    end
    new_path, warnings = quietly(true, keep_stdout: true) { restore_post(slug, found.first) }
    warnings.unshift(t('cli.ambiguous_one_readable', slug: slug).strip) if skipped
    warnings = without_own_report(warnings, 'cli.restored_label')
    deployed = rebuild_if_asked(rebuild, warnings)
    acted_answer(new_path, warnings, rebuilt: deployed)
  end
end

# `rebuild --json`: the same build and deploy, the lines it would print
# kept out of the answer. A held lock is a refusal a program can retry.
def rebuild_as_json(full:, force:)
  answer_json do
    ok, warnings = quietly(true) { rebuild_and_deploy(nil, full: full, force: force) }
    unless ok
      refuse('busy', t('cli.busy_for_program')) if Publishing.stopped_on_busy_lock?
      refuse('rebuild_failed', warnings.last(6).join(' '))
    end
    { 'ok' => true, 'deploy' => 'done', 'warnings' => warnings }
  end
end

# `empty trash|versions --json`: the count and the size the terminal asks
# somebody to type back; with --yes, the deletion too.
def empty_as_json(what, yes:)
  answer_json do
    case what
    when 'trash'
      dirs = trashed_dirs
      count = dirs.length
      size = dirs.sum { |d| dir_size(d) }
      sweep_trash(dirs) if yes && count.positive?
    when 'versions'
      doomed = doomed_versions
      count = doomed.length
      size = doomed.sum { |f| File.size(f) }
      doomed.each { |f| File.unlink(f) } if yes && count.positive?
    else
      refuse('empty_what', t('cli.empty_what'))
    end
    # `size` is always words: FileSize.human has none for nothing at all.
    { 'ok' => true, 'what' => what, 'count' => count, 'bytes' => size, 'size' => FileSize.human(size) || '0 B',
      'emptied' => yes && count.positive? }
  end
end

# `toot <slug> --json` / `bluesky <slug> --json`: the announcement sent by
# hand, with every reason it would not be as a code. --force answers the
# "this post is old -- announce it anyway?" question the terminal asks.
def announce_as_json(slug, wanted, force:)
  answer_json(writes: 'announce') do
    network = SiteConfig.comment_network
    if wanted == :mastodon
      refuse('wrong_network', t('cli.use_bluesky_command')) if network == :bluesky
      refuse('no_network', t('cli.no_network_toot')) if network.nil?
    else
      refuse('wrong_network', t('cli.use_toot_command')) unless network == :bluesky
    end
    path, _raw, post = post_for_json(slug)
    refuse('still_draft', t('cli.still_draft_toot', slug: slug)) if draft?(post)
    refuse('already_announced', t('cli.announcement_exists', url: Publishing.announcement_url(post))) if Publishing.announced?(post)
    refuse('unlisted', t('cli.unlisted_no_toot')) if Publishing.unlisted?(post)
    date = post_time!(post)
    year = PostAddress.date_year(post)
    unless force || Publishing.within_recency_window?(date)
      refuse('outside_window', t('cli.toot_outside_window_for_program', date: date.strftime(t('date_format'))))
    end
    if network == :bluesky
      # The same recovery cmd_bluesky runs first: an announcement whose
      # reply never came back is found on the account, not sent twice.
      candidates = [Publishing.post_url(post['slug'], year, page: PostAddress.page?(post))]
      candidates << Publishing.post_url(post['slug'], year, page: false) if PostAddress.page?(post)
      if (found = candidates.uniq.filter_map { |url| BlueskyPoster.find_announcement(url) }.first)
        AtomicWrite.write_json(path, post.merge('bluesky_url' => found[:url], 'bluesky_uri' => found[:uri]))
        next { 'ok' => true, 'slug' => slug, 'url' => found[:url], 'recovered' => true, 'warnings' => [] }
      end
    end
    fields, warnings = quietly(true, keep_stdout: true) { announce_post(post, year: year, date: date, force: force) }
    refuse('failed', warnings.last || t('cli.toot_failed')) if fields == false
    refuse('not_sent', warnings.join(' ')) if fields.nil?
    AtomicWrite.write_json(path, post.merge(fields))
    { 'ok' => true, 'slug' => slug, 'url' => fields['mastodon_url'] || fields['bluesky_url'],
      'recovered' => false, 'warnings' => warnings }
  end
end

# `props <slug> --set key=value --json`: the [e] screen's rows and the [c]
# key, written in one go. The words are the ones the screen shows --
# yes/no, and default for the two flags that have the site's own answer
# -- and a dash clears what the screen's first row would clear.
PROPERTY_KEYS = %w[series series_part tags type unlisted hero toc pinned].freeze

def apply_property_sets(post, sets)
  updated = post.dup
  sets.each do |pair|
    key, _, value = pair.partition('=')
    value = value.strip
    bad = -> { refuse('bad_property', t('cli.props_bad_property', key: key, value: value, keys: PROPERTY_KEYS.join(', '))) }
    case key
    when 'series'
      if value == '-' || value.empty?
        # The part number goes with it, the way the screen's first row
        # takes it: a number without a series is a field nothing reads.
        updated.delete('series')
        updated.delete('series_part')
      else
        updated['series'] = value
      end
    when 'series_part'
      if value == '-' then updated.delete('series_part')
      elsif value.match?(/\A[1-9]\d{0,3}\z/) then updated['series_part'] = value.to_i
      else bad.call
      end
    when 'tags'
      if value == '-'
        updated['tags'] = []
      else
        tags = tags_from_frontmatter(value)
        tags.empty? ? bad.call : updated['tags'] = tags
      end
    when 'type'
      if value == '-' then updated.delete('type')
      elsif ContentType::PRIORITY.include?(value) then updated['type'] = value
      else bad.call
      end
    when 'unlisted', 'pinned'
      case value
      when 'yes' then updated[key] = true
      when 'no' then updated.delete(key)
      else bad.call
      end
    when 'hero', 'toc'
      case value
      when 'yes' then updated[key] = true
      when 'no' then updated[key] = false
      when 'default' then updated.delete(key)
      else bad.call
      end
    else
      bad.call
    end
  end
  if updated['series_part'] && updated['series'].to_s.strip.empty?
    refuse('bad_property', t('cli.series_part_needs_series'))
  end
  updated
end

# The properties screen after a write: the same object `props --json`
# reads, plus what the write did to the site.
def props_after(slug, warnings, deployed)
  props_as_json(slug).merge('deploy' => deploy_word(deployed), 'warnings' => warnings)
end

# One writer of a post's fields at a time, and the post read INSIDE the
# turn. Two `props --set` sent together each read the post, each wrote it
# whole, and the second took the first one's change away with it while
# both answered ok (fleet, 8. 10. 2026). Under the lock every other writer
# of the archive takes -- the scheduler, a build, the queue -- the one that
# comes second is told the blog is busy, in the words `schedule` uses for
# the same thing, and writes nothing. The rebuild that may follow is not
# part of the turn: it takes the lock for itself.
def with_post_for_write(slug)
  held, = quietly(true, keep_stdout: true) do
    RunLock.hold(ROOT, label: 'props') do
      path, _raw, post = post_for_json(slug)
      yield path, post
      :written
    end
  end
  refuse('busy', t('cli.busy_for_program')) if held == RunLock::BUSY
end

def props_set_as_json(slug, sets:, rebuild:)
  answer_json do
    warnings = []
    with_post_for_write(slug) do |path, post|
      updated = apply_property_sets(post, sets)
      if truthy_frontmatter?(updated['pinned']) && !truthy_frontmatter?(post['pinned'])
        # The note toggle_pin prints: only one pin ever shows.
        other = load_posts_summary.find { |p| p[:pinned] && p[:slug] != slug }
        warnings << t('cli.pin_other', slug: other[:slug]) if other
      end
      AtomicWrite.write_json(path, updated)
    end
    props_after(slug, warnings, rebuild_if_asked(rebuild, warnings))
  end
end

# `props <slug> --drop-address <address> --json`: the [a] screen's one action.
#
# kind: which of the post's lists, where an address stands in more than
# one of them -- its own and a translation's, or two translations'. The
# screen picks a ROW; a program named an address, got the first row that
# held it, and that was the one `check` had just advised keeping (the
# list the root leads to). Named once, an address in two lists is
# refused with the kinds it could mean.
def props_drop_address_as_json(slug, address, rebuild:, kind: nil)
  answer_json do
    with_post_for_write(slug) do |path, post|
      held = address_entries(post).select { |_, value| value == address }
      refuse('address_unknown', t('cli.props_address_unknown', address: address)) if held.empty?
      entries = kind.nil? ? held : held.select { |key, _| key == kind }
      # A kind the address does not stand under is its own mistake, and
      # was "the post has no such address" about one it had (third fleet,
      # 10. 10. 2026).
      refuse('kind_unknown', t('cli.props_kind_unknown', address: address, kind: kind, kinds: held.map(&:first).uniq.join(', '))) if entries.empty?
      # Twice in ONE list is one address written twice, not two meanings:
      # without_address takes every copy out, as the screen does.
      kinds = entries.map(&:first).uniq
      refuse('address_ambiguous', t('cli.props_address_ambiguous', address: address, kinds: kinds.join(', '))) if kinds.size > 1
      key, former = entries.first
      AtomicWrite.write_json(path, without_address(post, key, former))
    end
    warnings = []
    props_after(slug, warnings, rebuild_if_asked(rebuild, warnings))
  end
end

# `props <slug> --rename <new> --yes --json`: the [r] key with its answer
# and its confirmation given. A draft's preview is rebuilt as the screen
# rebuilds it; a published post's rename waits for --rebuild like the
# screen waits for the answer to its question.
def rename_as_json(slug, input, rebuild:)
  answer_json(writes: 'rename') do
    path, _raw, post = post_for_json(slug)
    new_slug, problem = rename_check(post, path, input)
    refuse(problem.first, problem.last) if problem
    _new_path, warnings = quietly(true, keep_stdout: true) { rename_apply(path, post, new_slug) }
    deployed = if draft?(post)
                 done, more = quietly(true) { rebuild_and_deploy(t('cli.updating_preview')) }
                 warnings.concat(more)
                 done
               else
                 rebuild_if_asked(rebuild, warnings)
               end
    props_after(new_slug, warnings, deployed)
  end
end

# `props <slug> --versions --json`: the [v] list.
def version_time(name)
  m = name.match(/\A(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})/)
  m && Time.new(m[1].to_i, m[2].to_i, m[3].to_i, m[4].to_i, m[5].to_i, m[6].to_i)
end

def versions_as_json(slug)
  answer_json do
    path, = post_for_json(slug)
    year = File.basename(File.dirname(path))
    rows = PostVersions.list(slug, year, content_dir: CONTENT_DIR).map do |file|
      name = File.basename(file, '.json')
      { 'name' => name, 'date' => version_time(name)&.iso8601, 'label' => PostVersions.human_stamp(name) }
    end
    { 'ok' => true, 'slug' => slug, 'year' => year, 'versions' => rows }
  end
end

# `props <slug> --restore-version <name> --yes --json`: one of them chosen.
# The preview is rebuilt as the screen rebuilds it, without asking.
def restore_version_as_json(slug, name)
  answer_json(writes: 'restore-version') do
    path, = post_for_json(slug)
    year = File.basename(File.dirname(path))
    file = PostVersions.list(slug, year, content_dir: CONTENT_DIR).find { |f| File.basename(f, '.json') == name }
    refuse('version_unknown', t('cli.props_version_unknown', name: name)) unless file
    restored = begin
      JSON.parse(File.read(file, encoding: 'utf-8'))
    rescue JSON::ParserError, SystemCallError => e
      refuse('version_unreadable', "#{File.basename(file)}: #{e.class} -- #{e.message.lines.first.to_s.strip[0, 80]}")
    end
    restore_version(path, restored)
    deployed, warnings = quietly(true) { rebuild_and_deploy(t('cli.updating_preview')) }
    props_after(slug, warnings, deployed)
  end
end

# `queue --up <slug> --json`, `--down`, `--move <slug> --to <n>`: the [u],
# [d] and [m] keys, the post named rather than under a cursor. The answer
# is the queue as it stands afterwards. Nothing is rebuilt: the screen
# rebuilds once on the way out, and a program calls `rebuild --json` when
# it is done moving things.
def queue_move_as_json(which, slug, to)
  # Under the archive's lock from the first read: the queue was read above
  # it, and a cancel landing in the gap made the move answer `refused`
  # with the editor's sentence about a post changed on disk (third fleet,
  # 10. 10. 2026).
  answer_json(writes: 'queue') do
    entries = queue_entries
    matches = entries.each_index.select do |i|
      [entries[i][:slug], "#{File.basename(File.dirname(entries[i][:path]))}/#{entries[i][:slug]}"].include?(slug)
    end
    refuse('not_scheduled', t('cli.schedule_not_scheduled', slug: slug)) if matches.empty?
    if matches.size > 1
      refuse('ambiguous_slug', t('cli.ambiguous_slug', slug: slug, count: matches.size),
             'years' => matches.map { |i| File.basename(File.dirname(entries[i][:path])) })
    end
    index = matches.first
    first_future = entries.index { |entry| entry[:time] > Time.now }
    overdue = ->(i) { first_future.nil? || i < first_future }
    QUEUE_MOVE[:busy] = false
    moved, warnings = quietly(true, keep_stdout: true) do
      case which
      when :up then queue_swap(entries, index, index - 1)
      when :down then queue_swap(entries, index, index + 1)
      when :move
        target = Integer(to.to_s, exception: false)
        refuse('bad_position', t('cli.queue_bad_position', count: entries.size)) unless target&.between?(1, entries.size)
        target -= 1
        refuse('overdue', queue_overdue_refusal) if overdue.call(index) || overdue.call(target)
        target == index ? true : queue_carry_apply(entries, index, target)
      end
    end
    # A lock somebody else holds is not "first, last, or its time has
    # passed": a program told not_moved stops offering the move, and one
    # told busy tries again -- which is the right thing to do when a
    # build happened to be running.
    refuse('busy', t('cli.busy_for_program')) if !moved && QUEUE_MOVE[:busy]
    refuse('not_moved', warnings.join(' ')) unless moved
    # The queue in the answer IS the report of the move; the sentence the
    # screen says about it is not a warning.
    { 'ok' => true, 'queue' => queue_rows, 'scheduler' => queue_scheduler,
      'warnings' => without_own_report(warnings, 'cli.queue_swapped', 'cli.queue_carried') }
  end
end

def queue_rows
  queue_entries.each_with_index.map do |entry, index|
    { 'position' => index + 1, 'date' => entry[:time].iso8601, 'slug' => entry[:slug],
      'year' => File.basename(File.dirname(entry[:path])), 'title' => post_name_for(entry[:post]),
      'overdue' => entry[:time] <= Time.now }
  end
end

# Who publishes the queue, for a program that shows it: when something
# last ran it, or null where nothing ever has. A row can say `overdue`,
# and only this says whether waiting will help -- with null the reader
# offers to publish the post now instead of showing a clock.
def queue_scheduler
  last = Publishing.scheduler_last_run
  { 'last_run' => last && last.iso8601 }
end

def queue_as_json
  puts JSON.pretty_generate('ok' => true, 'queue' => queue_rows, 'scheduler' => queue_scheduler)
end

# How much of a post's text `match` carries: the terminal cuts the same
# line to its own width, a program has none, and a phone shows about this.
LIST_MATCH_WIDTH = 120

# `list --search=<query>`: the search `browse` runs behind [/], for a
# caller with no screen to type it into. The same query language as the
# screen and the site's search box (SearchQuery), over the same text
# (PostText.searchable) -- so the three answer one question one way. An
# empty query, or one of nothing but exclusions, matches nothing, as it
# does there.
def list_search(query)
  tokens = SearchQuery.parse(query)
  search_entries.filter_map do |file, entry|
    next unless SearchQuery.match?(entry['folded'].to_s, tokens)

    summary = entry['summary'].transform_keys(&:to_sym)
    key = "#{File.basename(File.dirname(file))}/#{summary[:slug]}"
    summary.merge(path: file, key: key,
                  match: browse_context({ text: entry['text'].to_s }, tokens, LIST_MATCH_WIDTH, {}, key))
  end
end

# The archive's search index (lib/search_index.rb): every post file with
# the row `list` prints for it and the words a query is matched against,
# read from the posts only where a post changed since it was last asked.
# The languages are all the site publishes: a label a language gives a
# tag is a word a reader of that language types.
def search_entries(warn_unreadable: true)
  labels = SearchIndex.tag_labels(ROOT, Array(SiteConfig.get('site', 'locales', default: [])).map(&:to_s))
  files = PathGlob.under(CONTENT_DIR, '*', '*.json')
  SearchIndex.load(root: ROOT, files: files, stamp: SearchIndex.stamp(ROOT, labels)) do |file|
    post = JSON.parse(File.read(file, encoding: 'utf-8'))
    raise JSON::ParserError, "not a post object (#{post.class})" unless post.is_a?(Hash)

    { 'summary' => post_summary_of(post, file).transform_keys(&:to_s) }.merge(SearchIndex.words(post, labels))
  rescue JSON::ParserError, SystemCallError => e
    warn t('cli.unreadable_post', path: file, error: e.message.lines.first.to_s.strip[0, 100]) if warn_unreadable
    nil
  end
end

def cmd_list(filters)
  searching = !filters[:search].nil?
  posts = (searching ? list_search(filters[:search]) : load_posts_summary).select do |p|
    next false if filters[:tag] && !p[:tags].map(&:downcase).include?(filters[:tag].downcase)
    next false if filters[:type] && p[:type] != filters[:type]
    next false if filters[:drafts] && p[:state] != DRAFT

    true
  end
  # A post whose date is missing or unreadable sorts last instead of
  # ending the command: `list` is one of the ways somebody goes LOOKING for
  # the post that is broken, and a raw comparison error out of sort_by
  # named neither the file nor the problem.
  posts.sort_by! { |p| p[:date].to_s }
  posts.reverse!
  return list_as_json(posts, search: filters[:search]) if filters[:json]

  posts.each { |p| puts summary_row(p, localized: false) }
  drafts = posts.count { |p| p[:state] == DRAFT }
  count = t('cli.post_count', count: posts.size, drafts_suffix: drafts.positive? ? t('cli.drafts_suffix', count: drafts) : '')
  # The tally is for a person, so it goes where a person is looking. Down
  # a pipe it would be three more lines that are not posts -- and this
  # command exists to be piped, so `| wc -l` has to answer the question
  # it looks like it is answering.
  if $stdout.tty?
    puts count
    puts
  else
    warn count
  end
end

# --- browsing the archive --------------------------------------------
#
# `list` prints the whole archive and scrolls it past you -- fine down a
# pipe, useless as a way to look around 4000 posts. This is the same data
# as a screen you can stay in: filters, a live search that speaks the same
# query language as the site's search box, a look at the post under the
# cursor, and Enter to open it.

# The keys this screen claims. Deliberately none of the letters that mean
# an ACTION elsewhere in the CLI -- p is "publish" in three dialogs and x
# is "delete" in two, and a key whose meaning depends on which screen you
# are looking at is a key that will eventually be pressed on the wrong
# one. Preview is the space bar, the way every file manager does it.
BROWSE_HOT_KEYS = ['/', 't', 's', 'g', 'z', ' '].freeze

# The title is what a person recognises a post by, so it goes where the
# eye lands. Over half of an imported archive has no title at all (a
# tweet, a photo) -- those show the slug instead, dimmed, because it is
# derived from the text and reads well enough to pick from. `list` keeps
# the slug-first row: on the command line the slug is the thing you copy
# into the next command.
def browse_row(post)
  title = post[:title].to_s.strip
  label = title.empty? ? Tui.paint(post[:slug], :dim) : title
  "#{row_date(post)}  [#{post[:type]}]#{state_marker(post, localized: true)}  #{label}"
end

def browse_posts
  PathGlob.under(CONTENT_DIR, '*', '*.json').filter_map do |file|
    summary = post_summary(file)
    # Keyed by year/slug, not slug: backdating makes the same slug in two
    # years easy (the archive really has such pairs), and a slug-keyed
    # index let one post's text answer searches for the other.
    summary&.merge(path: file, key: "#{File.basename(File.dirname(file))}/#{summary[:slug]}")
  end.sort_by { |post| post[:date].to_s }.reverse
end

# Built on the first search and not before it: reading and folding every
# post costs a couple of seconds on a large archive, and someone who only
# came to scroll through last month should not pay for a search they never
# ran. Keeping the plain text as well as the folded form is what lets the
# screen show WHY a post matched.
def browse_index(posts)
  Tui.spinner(t('cli.browse_indexing', count: posts.size)) do
    # Kept between runs (lib/search_index.rb): only a post that changed
    # is read again. post_summary already warned about a file that
    # cannot be read; here such a post simply matches nothing.
    entries = search_entries(warn_unreadable: false)
    posts.each_with_object({}) do |summary, index|
      entry = entries[summary[:path]]
      index[summary[:key]] = entry ? { text: entry['text'].to_s, folded: entry['folded'].to_s } : { text: '', folded: '' }
    end
  end
end

def browse_state_match?(post, state)
  case state
  when 'unpublished' then post[:state] == DRAFT
  when 'draft' then post[:state] == DRAFT && !post[:scheduled]
  when 'scheduled' then !post[:scheduled].nil? && post[:scheduled] != false
  when 'pinned' then !!post[:pinned]
  else post[:state] != DRAFT
  end
end

def browse_filtered(posts, filters, index, tokens)
  posts.select do |post|
    next false if filters[:type] && post[:type] != filters[:type]
    next false if filters[:state] && !browse_state_match?(post, filters[:state])
    next false if filters[:tag] && post[:tags].none? { |tag| Slug.fold(tag) == Slug.fold(filters[:tag]) }
    next true if tokens.empty?

    SearchQuery.match?(index.to_h.dig(post[:key], :folded).to_s, tokens)
  end
end

def browse_status(filters, query, searching, shown, total)
  if searching
    return [t('cli.browse_searching', query: query),
            t('cli.browse_of_total', count: shown, total: total)]
  end

  parts = []
  parts << t('cli.browse_filter_type', value: filters[:type]) if filters[:type]
  parts << t('cli.browse_filter_state', value: t("cli.browse_state_#{filters[:state]}")) if filters[:state]
  parts << t('cli.browse_filter_tag', value: filters[:tag]) if filters[:tag]
  parts << t('cli.browse_filter_search', query: query) unless query.to_s.strip.empty?
  return [t('cli.browse_heading'), t('cli.browse_total', count: total)] if parts.empty?

  [t('cli.browse_filter_prefix', filters: parts.join(' · ')),
   t('cli.browse_of_total', count: shown, total: total)]
end

# Folding character by character, keeping the position each folded
# character came from -- so a hit found in the folded text can be shown
# from the original, with its diacritics and capitals intact. Whitespace
# is passed through as a single space rather than folded away, which is
# what Slug.fold does to a lone space and would otherwise glue every word
# to the next one.
def fold_with_offsets(text)
  folded = +''
  offsets = []
  text.each_char.with_index do |char, position|
    piece = char.match?(/\s/) ? ' ' : Slug.fold(char)
    piece.each_char { offsets << position }
    folded << piece
  end
  [folded, offsets]
end

# One line of the post's own text around the first word that matched --
# the answer to "why is this in my results?", which a full-text search
# owes the reader. Only ever computed for the row under the cursor, and
# cached, because folding a post character by character is not something
# to repeat on every arrow key.
def browse_context(entry, tokens, width, cache, slug)
  return nil if entry.nil? || tokens.empty?

  # Keyed by the query too: the one line whose whole job is explaining
  # the CURRENT match must not answer with the fragment that matched the
  # previous one after the user backspaces and types something else.
  cache_key = [slug, tokens.map(&:text).join(' ')]
  cache[cache_key] ||= begin
    text = entry[:text].to_s
    folded, offsets = fold_with_offsets(text)
    token = tokens.reject(&:negated).find { |candidate| folded.include?(candidate.text) }
    if token.nil? || text.empty?
      ''
    else
      at = offsets[folded.index(token.text)] || 0
      start = [at - 30, 0].max
      fragment = text[start, width].to_s.strip
      "#{start.positive? ? '…' : ''}#{fragment}#{start + width < text.length ? '…' : ''}"
    end
  end
  cache[cache_key].empty? ? nil : cache[cache_key]
end

def browse_pick_type(posts)
  counts = posts.group_by { |post| post[:type] }.transform_values(&:size).sort_by { |type, count| [-count, type] }
  rows = [format('%-14s %d', t('cli.browse_filter_none'), posts.size)] +
         counts.map { |type, count| format('%-14s %d', type, count) }
  index = Tui.menu(rows, hint: t('cli.browse_menu_hint'))
  return :cancel if index.nil?

  index.zero? ? nil : counts[index - 1].first
end

BROWSE_STATES = %w[published draft scheduled pinned].freeze

def browse_pick_state(posts)
  counts = BROWSE_STATES.map { |state| [state, posts.count { |post| browse_state_match?(post, state) }] }
  rows = [format('%-14s %d', t('cli.browse_filter_none'), posts.size)] +
         counts.map { |state, count| format('%-14s %d', t("cli.browse_state_#{state}"), count) }
  index = Tui.menu(rows, hint: t('cli.browse_menu_hint'))
  return :cancel if index.nil?

  index.zero? ? nil : counts[index - 1].first
end

# 1893 tags on a real archive, so this is a scrollable list of its own,
# ordered by how much of the archive each one covers -- and a tag can be
# typed instead, which is faster than arrowing to it.
def browse_pick_tag(posts)
  counts = Hash.new(0)
  posts.each { |post| post[:tags].each { |tag| counts[tag] += 1 } }
  return nil if counts.empty?

  entries = counts.sort_by { |tag, count| [-count, Slug.fold(tag)] }
  width = entries.map { |tag, _| tag.length }.max.clamp(8, 32)
  rows = [format("%-#{width}s %d", t('cli.browse_filter_none'), posts.size)] +
         entries.map { |tag, count| format("%-#{width}s %d", tag, count) }
  # numeric_pick: false -- the rows carry no visible numbers, and real
  # archives have tags NAMED "365" or "5800"; resolving a typed number as
  # a row index silently filtered on whatever sat on that row and made
  # the numeric tag unreachable by typing.
  choice = Tui.menu(rows, hint: t('cli.browse_tag_menu_hint'), allow_text: true,
                          numeric_pick: false,
                          text_prompt: t('cli.browse_tag_prompt'))
  return :cancel if choice.nil?
  return choice.strip if choice.is_a?(String)

  choice.zero? ? nil : entries[choice - 1].first
end

# The post as its own text, wrapped to the terminal: the same markdown
# `edit` opens, so there is one answer in this engine to "what does this
# post say" rather than a second renderer to keep in step. Media lines are
# the exception -- an absolute path into media.nosync is noise in a
# preview, where the file name and the alt text are the whole point.
def browse_preview_lines(post, markdown, width)
  markdown.split("\n").flat_map do |line|
    case line
    when /\A!!\[(.*?)\]\((.*?)\)\z/
      [t('cli.browse_preview_media', file: File.basename(Regexp.last_match(2)),
                                     caption: Regexp.last_match(1).empty? ? t('cli.browse_preview_no_caption') : Regexp.last_match(1))]
    when /\A!\[(.*?)\]\((.*?)(?: "(.*)")?\)\z/
      [t('cli.browse_preview_image', file: File.basename(Regexp.last_match(2)),
                                     alt: Regexp.last_match(1).empty? ? t('cli.browse_preview_no_caption') : Regexp.last_match(1))]
    else
      wrap_to_width(line, width)
    end
  end
end

def wrap_to_width(line, width)
  return [''] if line.strip.empty?

  out = []
  current = +''
  line.split(/\s+/).each do |word|
    # A URL longer than the terminal is one "word" -- broken here rather
    # than left for the row truncation, which would hide the rest of it.
    word.scan(/.{1,#{width}}/m).each do |piece|
      if current.empty?
        current = +piece
      elsif current.length + 1 + piece.length <= width
        current << ' ' << piece
      else
        out << current
        current = +piece
      end
    end
  end
  out << current unless current.empty?
  out
end

# On a site in more than one language, [l] walks the preview through them:
# the original, then each other language the site publishes, then back
# (Pavel, #86) -- checking a translation without opening the post. A
# language with nothing written shows the original under a status that
# says so, rather than an empty screen or a silent original that reads as
# if it were the translation. A site in one language gets no key at all.
def browse_preview(summary)
  post = JSON.parse(File.read(summary[:path], encoding: 'utf-8'))
  year = File.basename(File.dirname(summary[:path]))
  langs = [nil] + other_languages
  shown = 0
  loop do
    lang = langs[shown]
    translated = lang && language_state(post, lang) != :none
    source = translated ? post['translations'][lang] : post
    lines = browse_preview_page(summary, post, source, year)
    side = if lang.nil? then ''
           elsif translated then t('cli.browse_preview_language', language: language_name(lang))
           else t('cli.browse_preview_no_translation', language: language_name(lang))
           end
    state = { selected: 0, offset: 0 }
    many = langs.size > 1
    # The language is the left of the status, not the right: a narrow
    # terminal drops the right-hand side whole, and the original then stood
    # under a bare "preview" as if it were the translation (fleet over
    # 1.12.1, W2). For the same reason [l] leads the keys -- they are cut
    # from the second-to-last one.
    status = side.empty? ? t('cli.browse_preview_status') : side
    result = Tui.browse(state, keys: t(many ? 'cli.browse_preview_keys_lang' : 'cli.browse_preview_keys'),
                               empty: t('cli.browse_preview_empty'), cursor: false, hot_keys: many ? ['l'] : []) do
      [lines, [status, '']]
    end
    # Only [l] turns the page to the next language. Enter leaves, as it did
    # before there were languages here; taking any answer for [l] made Enter
    # walk the languages, and on a site in one language repaint the same
    # page for ever (W1).
    break unless result.is_a?(Array) && result[0] == :key && result[1] == 'l'

    shown = (shown + 1) % langs.size
    print "\e[2J\e[H"
  end
  puts
rescue JSON::ParserError, SystemCallError => e
  puts t('cli.unreadable_post', path: summary[:path], error: e.message.lines.first.to_s.strip[0, 100])
  puts
end

# One language of the preview: its title and text, with the date, type,
# slug and tags of the post, which a translation shares.
#
# A translation somebody started -- a title, an excerpt -- and no text yet
# showed an empty page under the language's name, as if the text were
# blank (W3). And a content the Markdown writer cannot read (a block that
# is null, a text block with no text) ended the whole wizard in a backtrace
# from the preview, the one screen whose job is only to look (W4; for the
# original's own content it did so in 1.12 already). Both say what they are.
def browse_preview_page(summary, post, source, year)
  width = [Tui.term_width - 4, 40].max
  body = begin
    blocks = Array(source['content'])
    if blocks.empty? && !source.equal?(post)
      [t('cli.browse_preview_no_text')]
    else
      markdown = MarkdownWriter.blocks_to_markdown(blocks, File.join(MEDIA_DIR, year, summary[:slug]))
      browse_preview_lines(post, markdown, width)
    end
  rescue StandardError => e
    [t('cli.browse_preview_unreadable', error: e.message.lines.first.to_s.strip[0, 100])]
  end
  title = source['title'].to_s.empty? ? post['title'].to_s : source['title'].to_s
  header = [Tui.paint(title.empty? ? summary[:slug] : title, :bold),
            "#{row_date(summary)}  ·  [#{summary[:type]}]#{state_marker(summary, localized: true)}  ·  #{summary[:slug]}"]
  header << t('cli.browse_preview_tags', tags: post['tags'].join(', ')) unless (post['tags'] || []).empty?
  header + [''] + body
end

# Time.parse with the file's own sentence instead of a backtrace -- a
# hand-typed frontmatter date ("za tyden nekdy") used to end the run as
# an uncaught ArgumentError while the editor buffer sat recoverable.
def parse_frontmatter_date!(raw_value, interactive: true)
  Time.parse(raw_value)
rescue ArgumentError
  # The editor route can say "your text is in the buffer, reopen the post
  # once you have fixed it" -- there is a buffer and reopening is the
  # repair. With a file no buffer was ever written (writing one would
  # have discarded somebody else's), and the repair is to edit the file
  # that is still sitting there.
  refuse('bad_date', t(interactive ? 'cli.frontmatter_date_invalid' : 'cli.frontmatter_date_invalid_file', value: raw_value))
end

def cmd_browse(filters = {})
  # Piped runs keep the line-based list they always got: there is no
  # screen to scroll and no keys to press.
  return cmd_list(filters) unless Tui.interactive?

  posts = browse_posts
  if posts.empty?
    puts t('cli.no_posts_to_pick')
    puts
    return
  end

  # 'unpublished', not 'draft'. The browse menu's own 'draft' means
  # "a draft that is NOT scheduled", because it offers 'scheduled'
  # alongside it -- but `--drafts` is the flag `list` also has, and there
  # it means everything unpublished. So `browse --drafts` hid the post
  # going out tomorrow, which is the one a person asking for their drafts
  # most wants to see, and said nothing about having hidden it.
  active = { type: filters[:type], state: filters[:drafts] ? 'unpublished' : nil, tag: filters[:tag] }
  index = nil
  contexts = {}
  view = []
  state = { selected: 0, offset: 0, query: '' }

  loop do
    result = Tui.browse(state,
                        keys: t('cli.browse_keys'),
                        empty: t('cli.browse_empty'),
                        hot_keys: BROWSE_HOT_KEYS,
                        search_hint: t('cli.browse_search_keys'),
                        context: lambda { |row|
                          post = view[row]
                          post && browse_context(index.to_h[post[:key]], SearchQuery.parse(state[:query]),
                                                 [Tui.term_width - 12, 40].max, contexts, post[:key])
                        }) do |query, searching|
      tokens = SearchQuery.parse(query)
      view = browse_filtered(posts, active, index, tokens)
      [view.map { |post| browse_row(post) }, browse_status(active, query, searching, view.size, posts.size)]
    end

    break if result.nil?

    kind, value, row = result
    if kind == :enter
      selected = view[value]
      next if selected.nil?

      # Everything below prints, so the frame this screen would repaint
      # over is gone -- the next pass starts a fresh one.
      #
      # Two newlines, not one. Tui.browse leaves its last row open on
      # purpose (a newline per keypress would scroll the screen, which is
      # the very thing the frame exists to stop), so the first one only
      # closes the keys row -- the post's summary line was landing right
      # against it. The second is the blank line the dialog stands on.
      state.delete(:lines)
      puts
      puts
      Tui.pause_and_clear(t('cli.wizard_continue_prompt')) unless post_crossroads(selected[:slug]) == :nothing
      posts = browse_posts
      # The screen comes back with the query still active, so the index
      # must come back with it -- nilling it made every post match
      # nothing and the archive showed "(nothing matches)" for a query
      # that had results a moment earlier. Rebuilt, not kept: the edit
      # may have changed exactly the text being searched.
      index = state[:query].to_s.strip.empty? ? nil : browse_index(posts)
      contexts.clear
      next
    end

    case value
    when '/'
      # The index is built here, before the typing starts, so the wait
      # happens once and in the open rather than under the first keystroke.
      index ||= browse_index(posts)
      contexts.clear
      state[:searching] = true
    when 't', 's', 'g'
      state.delete(:lines)
      puts
      picked = case value
               when 't' then browse_pick_type(posts)
               when 's' then browse_pick_state(posts)
               else browse_pick_tag(posts)
               end
      key = { 't' => :type, 's' => :state, 'g' => :tag }.fetch(value)
      active[key] = picked unless picked == :cancel
      state[:selected] = 0
      state[:offset] = 0
      print "\e[2J\e[H"
    when 'z'
      active.each_key { |name| active[name] = nil }
      state[:query] = ''
      state[:selected] = 0
      state[:offset] = 0
      contexts.clear
    when ' '
      selected = row && view[row]
      next if selected.nil?

      state.delete(:lines)
      puts
      browse_preview(selected)
      print "\e[2J\e[H"
    end
  end
  # Esc leaves the browser standing on its last frame, whose keys row
  # Tui.browse deliberately left open. The first newline closes it, the
  # second is the one blank line this command ends with -- without them
  # the wizard's "press a key" was printed straight under the keys, with
  # nothing between.
  # Nothing is left to read, so the wizard does not pause on it (#85).
  puts
  puts
  :nothing
end

# How many posts the pick_*_interactively menus offer. Was 10 back when
# Tui.menu printed every item it was handed, so the list had to fit on
# screen by construction; now that the menu scrolls, the only real cost
# of a longer list is how far you might have to arrow through it -- and
# typing a slug directly still short-circuits that entirely.
RECENT_LIST_COUNT = 50

def recent_posts(limit)
  posts = load_posts_summary
  # A post whose date is missing or unreadable sorts last instead of
  # ending the command: `list` is one of the ways somebody goes LOOKING for
  # the post that is broken, and a raw comparison error out of sort_by
  # named neither the file nor the problem.
  posts.sort_by! { |p| p[:date].to_s }
  posts.reverse!
  posts.first(limit)
end

# Shared by pick_slug_interactively/pick_draft_interactively: numbers the
# given posts, lets the user answer with either that number or a literal
# slug typed directly (unchanged behavior for anything that isn't a plain
# in-range digit).
# Esc in a picker is a way back, not an error. On the command line it ends
# the command as it always did -- "Cancelled." and a non-zero exit, which a
# script reading the status relies on. Under the wizard it raises
# PickCancelled instead, which run_wizard_choice turns into :nothing: the
# menu comes straight back, with no "press any key" under a single word
# (Pavel, #85). A SystemExit, so every place that already lets an abort
# through lets this through too.
class PickCancelled < SystemExit; end

WIZARD_STATE = { running: false }

def cancel_pick!
  raise PickCancelled, 1 if WIZARD_STATE[:running]

  abort t('cli.cancelled_empty')
end

#
# `header` is said above the list. In a terminal it goes into the menu's
# own frame, which paints from the top of the window on every keypress: a
# line printed before the menu was the first thing its first frame wiped,
# so it was never seen there (Pavel, #90).
def pick_from_list(posts, empty_message, header: nil)
  abort "#{empty_message}\n\n" if posts.empty?

  # In a terminal: an arrow-key menu (digits still quick-select, typing
  # letters falls back to entering a slug). Piped input keeps the
  # numbered list exactly as before.
  if Tui.interactive?
    # Numbered as the piped list is: a typed number picks that row of the
    # whole list, and with fifty rows and no numbers "35" was a guess
    # (Pavel, #82).
    width = posts.size.to_s.length
    choice = Tui.menu(posts.each_with_index.map { |p, i| "#{(i + 1).to_s.rjust(width)}) #{summary_row(p)}" },
                      hint: t('cli.menu_hint'), allow_text: true,
                      header: Array(header),
                      text_prompt: t('cli.enter_number_or_slug'))
    cancel_pick! if choice.nil?
    puts
    return choice.is_a?(Integer) ? posts[choice][:slug] : choice
  end

  Array(header).each { |line| puts line }
  posts.each_with_index do |p, i|
    puts "#{i + 1}) #{summary_row(p)}"
  end
  puts
  print t('cli.enter_number_or_slug')
  input = $stdin.gets&.strip.to_s
  # Closing the prompt's row FIRST -- a pipe echoes nothing, so an abort
  # taken before this printed its refusal onto the prompt itself. The other
  # numbered pickers here (pick_among_years, address_pick) already close
  # theirs on the line after the read, for the same reason.
  puts
  abort t('cli.cancelled_empty') if input.empty?

  if input =~ /\A\d+\z/ && (1..posts.size).cover?(input.to_i)
    posts[input.to_i - 1][:slug]
  else
    input
  end
end

# Lets `edit`/`delete` be called with no slug: shows the RECENT_LIST_COUNT
# most recent posts regardless of state.
def pick_slug_interactively
  recent = recent_posts(RECENT_LIST_COUNT)
  # A list that ends before the archive does says so, and where the rest
  # is: older posts are reached by their slug here or by searching in the
  # Archive.
  total = recent.length == RECENT_LIST_COUNT ? load_posts_summary.length : recent.length
  note = (t('cli.recent_only', shown: recent.length, total: total) if total > recent.length)
  pick_from_list(recent, t('cli.no_posts_to_pick'), header: note)
end

# Lets `publish` be called with no slug: publishing an already-published post
# doesn't make sense, so this offers drafts only -- unlike edit/delete's
# pick_slug_interactively, which shows recent posts of any state.
def pick_draft_interactively
  drafts = load_posts_summary.select { |p| p[:state] == DRAFT }
  drafts.sort_by! { |p| p[:date] }
  drafts.reverse!
  pick_from_list(drafts.first(RECENT_LIST_COUNT), t('cli.no_drafts_to_publish'))
end

# Lets `unpublish` be called with no slug: offers only published posts --
# reverting a draft to draft makes no sense, symmetric with pick_draft_interactively.
def pick_published_interactively
  published = load_posts_summary.reject { |p| p[:state] == DRAFT }
  published.sort_by! { |p| p[:date] }
  published.reverse!
  pick_from_list(published.first(RECENT_LIST_COUNT), t('cli.no_published_posts'))
end

def trash_summary
  # Both layouts, the way restore_post's own lookup already does: posts have
  # been keyed by year inside the trash since the content tree was, and this
  # glob still described the flat one -- so `./blog.sh restore` with no slug,
  # and the wizard's whole Trash entry, answered "Trash is empty" over a full
  # trash. The engine's only undo, unreachable except by typing a slug the
  # author would have to remember.
  posts = (PathGlob.under(TRASH_DIR, '*', '*', 'post.json') +
           PathGlob.under(TRASH_DIR, '*', 'post.json'))
         .uniq.sort.filter_map { |f| post_summary(f) }
  # ...and the media `check --repair` set aside for posts that were never
  # deleted. Without these the list said "the trash is empty" over files
  # the engine itself had just put there and promised were restorable.
  media_only = PathGlob.under(TRASH_DIR, '*', '*', 'media').filter_map do |dir|
    slug = File.basename(File.dirname(dir))
    next if File.exist?(File.join(File.dirname(dir), 'post.json'))
    next if posts.any? { |p| p[:slug] == slug }

    # Same filter, and here it decides more than a number: a directory
    # whose files all begin with a dot counted as zero and was dropped
    # from the picker entirely -- hidden from the only undo the engine
    # has, rather than merely mislabelled.
    count = Dir.children(dir).reject { |f| SYSTEM_CRUFT.match?(f) }.size
    next if count.zero?

    # A date Time.parse can read: the row that draws this list parses it,
    # and a bare year ("2026") is an ArgumentError -- which took down the
    # whole trash picker, and with it the only undo the engine has.
    { slug: slug, title: t('cli.restore_media_count', count: count),
      year: File.basename(File.dirname(File.dirname(dir))),
      date: "#{File.basename(File.dirname(File.dirname(dir)))}-01-01T00:00:00+00:00" }
  end
  posts + media_only.uniq { |entry| entry[:slug] }
end

# Lets `restore` be called with no slug: offers the trash's contents, same
# pattern as the other pick_*_interactively helpers.
def pick_trash_interactively
  trashed = trash_summary
  trashed.sort_by! { |p| p[:date] }
  trashed.reverse!
  pick_from_list(trashed.first(RECENT_LIST_COUNT), t('cli.trash_empty'))
end

# Said out loud at the moment it happens. The post is saved and the file
# is copied either way -- since the build stopped treating "size unknown"
# as a tracking pixel, the image renders instead of vanishing -- but the
# page can't reserve space for it, and a HEIC won't display anywhere
# except Safari. (Whether to refuse or convert those is a per-installation
# choice: media.convert_heic, handled in convert_heic_attachments above --
# so by the time this runs, a HEIC only reaches here on an install that
# left the conversion off.)
def warn_unreadable_image(file)
  return unless file

  warn t('cli.image_dimensions_unknown', file: File.basename(file.to_s))
  warn t('cli.image_heic_hint') if File.extname(file.to_s).downcase.match?(/\A\.hei[cf]\z/)
end

# Markdown has no way to write a video's poster image, so re-parsing an
# edited post hands back a video block without one -- and the content-loss
# safeguard doesn't notice, because it counts block TYPES and a video that
# stays a video looks untouched. The file itself was never at risk (the
# cleanup list reads the original blocks too, for exactly this reason), but
# the JSON quietly lost the reference to it: 52 imported videos on sean.cz
# carry a poster, and no editor of a post could have put it back.
#
# Nothing renders a poster today, which is why this was a slow leak rather
# than a visible bug -- and why it had to be fixed before a renderer starts
# using the field, not after.
#
# The key is whatever the markdown could still name: a local video's file,
# or the video's own URL for an embedded one. Those are the only parts of
# the block that survive the round-trip, so they're the only honest way to
# recognise the same video coming back.
def restore_posters(blocks, original_blocks)
  posters = {}
  Array(original_blocks).each do |b|
    key = b.dig('media', 0, 'url') || b['url']
    posters[key] ||= b['poster'] if key && b['poster']
  end
  return if posters.empty?

  blocks.each do |b|
    next if b['poster']

    poster = posters[b.dig('media', 0, 'url') || b['url']]
    b['poster'] = poster if poster
  end
end

# The player address of a Funkwhale/Bandcamp embed, carried over from the
# stored post the same way a poster is -- and for the same reason: markdown
# cannot express it, so the round-trip hands back a block without it.
#
# Without this the re-lookup that follows decides whether a WORKING player
# survives an ordinary edit, and that lookup can fail for reasons that have
# nothing to do with the post: a laptop on a train, a service having a bad
# minute. Adding a sentence to a post then deleted its player, and the
# message said "editing and saving again retries" while doing the opposite.
# A block that never had a player still has none here, so its lookup runs
# as before.
def restore_embed_lookups(blocks, original_blocks)
  stored = {}
  Array(original_blocks).each do |block|
    url = block['url'].to_s
    stored[url] ||= block['embed_src'] if !url.empty? && block['embed_src']
  end
  return if stored.empty?

  blocks.each do |block|
    next if block['embed_src']

    src = stored[block['url'].to_s]
    block['embed_src'] = src if src
  end
end

# A block the new text did not change is saved as it was stored -- the
# very block, with everything on it.
#
# The three restores above each bring back one thing markdown cannot say
# (a poster, a player's address, where a file came from). There are more
# such things than anybody has listed, and an import is where they come
# from: a paragraph Tumblr marked as indented, as a list item or as a line
# of a chat; a video's provider and the address it was first seen at; the
# player a service handed over as HTML. None of them has a word in
# markdown, so the text an editor shows does not carry them, and a save
# rebuilt every block from that text: fixing one typo in a post rewrote
# every other block of it without them. Measured through the app's road
# on a real archive, 101 posts changed by being saved unchanged (fleet,
# 8. 10. 2026).
#
# So the question is asked the other way round: not "what did this block
# lose", one field at a time, but "did the author change it". A stored
# block is written out as the text an editor shows and read back, on its
# own: that is what it looks like when nobody has touched it -- which is
# not always what it was stored as, since a paragraph stored with a space
# at its end comes back without one. Where a block of the new text is
# written exactly like that, the stored block is what is saved. What the
# text changed is the author's, as parsed.
#
# Three kinds are left alone. A link card travels in the header, not in
# the text, and has its own road back. A stored block that does not read
# back as ONE block has no single block of the new text to be recognised
# in. And a block naming a file that ARRIVED with this save: what was
# measured from the bytes a moment ago is what is true now, and the stored
# block describes the file that was.
def keep_untouched_blocks(blocks, original_blocks, media_files, media_dir)
  here = File.expand_path(media_dir.to_s)
  arriving = media_files.reject { |source, _| File.dirname(File.expand_path(source.to_s)) == here }.values.map(&:to_s)
  written_as = lambda do |block|
    MarkdownWriter.blocks_to_markdown([block], nil)
  rescue StandardError
    nil
  end
  # Each stored block under what it is written as once read back; first
  # come, first kept, so two written alike keep the order they stood in.
  # What each reads back AS is kept too, for the second pass below.
  originals = Array(original_blocks).select { |block| block.is_a?(Hash) && block['type'] != 'link' }
  read_back = {}.compare_by_identity
  stored = Hash.new { |known, text| known[text] = [] }
  originals.each do |block|
    back = begin
      MarkdownParser.parse_body(written_as.call(block).to_s, media_dir, incoming_dir: nil, confined: true).first
    rescue StandardError, SystemExit
      nil
    end
    next unless back && back.size == 1

    read_back[block] = back.first
    text = written_as.call(back.first)
    stored[text] << block if text
  end

  kept = blocks.map do |block|
    next block if !block.is_a?(Hash) || block['type'] == 'link'

    names = []
    each_media_entry([block]) { |entry| names << entry['url'].to_s }
    next block if (names & arriving).any?

    text = written_as.call(block)
    (text && stored[text].shift) || block
  end
  carry_unsaid(kept, originals, read_back)
end

# What is never carried from a stored block to the one that rewrote it:
# its kind, and everything the text itself decides or another step fills
# in (restore_media_src, fill_image_dimensions).
UNCARRIED = %w[type text formatting items media poster embed_html].freeze

# A block the text REWROTE -- a word corrected in a paragraph -- is saved
# as parsed, and parsed it has only what markdown can say. What the stored
# block held beyond that went with it, unasked: the kind of a paragraph an
# import marked indented or as a line of chat (a list item became a
# paragraph in the middle of its list), a video's origin (`provider`,
# `url`). 317 blocks in 37 posts of sean.cz, and 13 videos (third fleet,
# 10. 10. 2026).
#
# So a rewritten block is paired with the stored block it rewrote and
# takes from it every key the TEXT could not have changed: one the stored
# block reads back as something else, where the new block says exactly
# what that read-back says -- nothing, or the default. A key the author
# could have written, a quote's marker or a caption, the new block
# decides. Paired only where the pairing is beyond doubt: between two
# blocks kept as stored, the rewritten blocks of a type are paired in order
# with the stored blocks of that type the window holds -- when there are as
# many of each. A paragraph inserted beside a corrected one makes two for
# one, and both stay unpaired, which is what happened before.
def carry_unsaid(kept, originals, read_back)
  # Where each block of the result stands among the originals: an index
  # for a block kept as stored, nil for one the text wrote anew.
  places = kept.map { |block| originals.index { |original| original.equal?(block) } }
  taken = places.compact
  bounds = [-1] + kept.each_index.select { |i| places[i] } + [kept.size]
  bounds.each_cons(2) do |lo, hi|
    from_index = lo.negative? ? 0 : places[lo] + 1
    to_index = hi == kept.size ? originals.size : places[hi]
    # Kept blocks that changed places leave no window between them.
    next if to_index <= from_index

    rewritten = ((lo + 1)...hi).select { |j| kept[j].is_a?(Hash) && kept[j]['type'] != 'link' }
    candidates = (from_index...to_index).reject { |k| taken.include?(k) }
    rewritten.group_by { |j| kept[j]['type'] }.each do |type, js|
      ks = candidates.select { |k| originals[k]['type'] == type }
      next unless ks.size == js.size

      js.zip(ks).each { |j, k| carry_from(originals[k], kept[j], read_back[originals[k]]) }
    end
  end
  kept
end

# One rewritten block takes from the stored block it rewrote every key the
# text could not have changed (carry_unsaid says which).
def carry_from(from, block, back)
  return unless back
  # The same file, or nothing is carried: a video replaced by another the
  # post already had keeps the new one's own origin, which is none.
  return if from.key?('media') && Array(from['media']).dig(0, 'url') != Array(block['media']).dig(0, 'url')

  from.each do |key, value|
    next if UNCARRIED.include?(key) || value == back[key] || block[key] != back[key]

    block[key] = value
  end
end

# The address a media file was downloaded from, carried over from the
# stored post exactly as a poster and an embed's player are -- and for the
# same reason: markdown has no way to say it, so MarkdownParser hands the
# blocks back without it.
#
# What it costs to lose is the next import. `src` is the only record of
# where a file came from -- nothing in a JPEG remembers -- and it is what
# lets a re-import recognise the files this archive already holds instead
# of fetching every one of them again. Editing one imported post used to
# quietly hand that post's images back to the network.
#
# Keyed per media entry rather than per block, because a gallery is one
# block with many files and each of them came from its own address.
def restore_media_src(blocks, original_blocks)
  stored = {}
  each_media_entry(original_blocks) do |entry|
    name = entry['url'].to_s
    stored[name] ||= entry['src'] if !name.empty? && entry['src']
  end
  return if stored.empty?

  each_media_entry(blocks) do |entry|
    next if entry['src']

    src = stored[entry['url'].to_s]
    entry['src'] = src if src
  end
end

# Every media entry in a list of blocks -- the files themselves and a
# video's poster, which is a file with an address of its own.
def each_media_entry(blocks)
  Array(blocks).each do |block|
    next unless block.is_a?(Hash)

    %w[media poster].each do |key|
      entries = block[key]
      next unless entries.is_a?(Array)

      entries.each { |entry| yield entry if entry.is_a?(Hash) }
    end
  end
end

def fill_image_dimensions(blocks, media_files, media_dir = nil)
  reverse = media_files.invert
  blocks.each do |b|
    next unless %w[image video].include?(b['type'])
    next if (b['media'] || []).empty?

    media = b['media'].first
    # Newly-attached images are read from their original source path (the
    # copy into media_dir hasn't happened yet at this point). Images that
    # already lived in media_dir (untouched during this edit) have no entry
    # in media_files, so fall back to reading the file that's still there --
    # without this, every re-edit of a post with existing images would wipe
    # their width/height and cause build_blog.rb's degenerate_image? filter
    # to silently drop them from the rendered page.
    src = reverse[media['url']] || (media_dir && File.join(media_dir, media['url'].to_s))
    src = nil unless src && File.exist?(src)
    dims = src ? (b['type'] == 'video' ? MediaDimensions.video(src) : MediaDimensions.image(src)) : nil
    if dims
      media['width'], media['height'] = dims
    else
      media.delete('width')
      media.delete('height')
      warn_unreadable_image(src || media['url'])
    end
  end
end

# Build and deploy as one step -- the mechanics (and the reasoning for
# the built-in --prune) live in Publishing.rebuild_and_deploy, shared
# with the scheduled-publish cron.
def rebuild_and_deploy(reason = nil, full: false, force: false)
  Publishing.rebuild_and_deploy(reason || t('cli.default_rebuild_reason'), full: full, force: force)
end

def maybe_rebuild
  puts
  # Esc answers "no" -- see import.rb: as Enter's twin it deployed.
  if Tui.key_choice(t('cli.rebuild_prompt'), escape: 'n') == 'n'
    puts
    return
  end

  rebuild_and_deploy
end

# A manual build+deploy not tied to a specific post -- e.g. after a manual
# template edit, when nothing else would otherwise trigger a rebuild.
def cmd_rebuild(full: false, force: false)
  return if rebuild_and_deploy(nil, full: full, force: force)

  # The lock's own exit code, same as the build and deploy scripts leave
  # with: somebody ran this by hand, and exit 0 reads as "a deploy
  # happened" to whatever invoked it. A genuine failure keeps exit 0 --
  # the .deploy-pending marker means the next scheduled run finishes the
  # job, which is what the lines above have just promised. In the wizard
  # the SystemExit is caught like every other cmd_* abort and only ends
  # this menu entry, not the session.
  exit RunLock::BUSY_EXIT if Publishing.stopped_on_busy_lock?

  # And a failure is not a success. It left with 0 -- the reasoning was that
  # the deploy-pending marker hands the job to the next scheduled run -- so a
  # script, a cron wrapper or a CI step read "rebuild failed" as "done"
  # (newcomer trial, 25. 9. 2026). The marker is still written; the status
  # now says what the lines above it say.
  exit 1
end

# --- empty ------------------------------------------------------------
#
# The way OUT of the two places the engine keeps things after you are done
# with them. Both had a way back -- `restore` for the trash, the version
# picker in `props` -- and no way out at all: emptying either meant `rm` on
# the server, which on a container install means `docker exec` without an
# alias. So both grew and nobody could say by how much.
#
# Confirmed by typing the COUNT rather than a yes: `delete` has you type the
# slug, and a trash has no slug to repeat back. The number is the one thing
# the person has just been shown, and typing it means having read it.
def confirm_count(prompt_key, count:, size:)
  print t(prompt_key, count: count, size: FileSize.human(size))
  answer = $stdin.gets&.strip
  return true if answer == count.to_s

  puts t('cli.empty_cancelled')
  false
end

def dir_size(path)
  PathGlob.under(path, '**', '*').sum { |f| File.file?(f) ? File.size(f) : 0 }
end

# Everything the trash holds, in both shapes: today's trash/<year>/<slug>/
# and the flat trash/<slug>/ an installation from before the trash grew
# years left behind. `restore` reads both, so `empty` has to delete both --
# otherwise half of it stays and the count somebody was shown was a lie.
#
# Found by DIRECTORY, not by post.json. `check --repair` sets a stray media
# file aside in here -- promising, correctly, that it can be brought back --
# and it arrives without a post beside it. Looking only for post.json meant
# `empty trash` announced an empty trash, exited 0 and deleted nothing,
# while `restore` handed the same files straight back: the command and its
# undo disagreeing about whether the trash existed. It is also the exact
# sequence doctor points the author at.
def trashed_dirs
  return [] unless Dir.exist?(TRASH_DIR)

  Dir.children(TRASH_DIR).sort.flat_map do |name|
    path = File.join(TRASH_DIR, name)
    next [] unless File.directory?(path)
    # A four-digit name is a year holding trashed things, not a thing.
    next [path] unless name.match?(/\A\d{4}\z/)

    Dir.children(path).sort.map { |slug| File.join(path, slug) }.select { |d| File.directory?(d) }
  end
end

def cmd_empty_trash
  dirs = trashed_dirs
  if dirs.empty?
    puts t('cli.empty_trash_none')
    return
  end

  size = dirs.sum { |d| dir_size(d) }
  return unless confirm_count('cli.empty_trash_confirm', count: dirs.length, size: size)

  sweep_trash(dirs)
  puts t('cli.empty_trash_done', count: dirs.length, size: FileSize.human(size))
end

def sweep_trash(dirs)
  dirs.each { |d| FileUtils.rm_rf(d) }
  # The year directories the posts sat in, when nothing else is left in
  # them: an empty trash should look empty.
  PathGlob.under(TRASH_DIR, '*').each do |d|
    Dir.rmdir(d) if File.directory?(d) && Dir.children(d).empty?
  rescue SystemCallError
    nil
  end
end

# The last version of each post stays. They exist to answer "give me back
# what I just overwrote", and that answer is the newest one -- emptying
# them completely would take away the thing they are for.
def doomed_versions
  root = PostVersions.versions_root(CONTENT_DIR)
  dirs = Dir.exist?(root) ? PathGlob.under(root, '*', '*').select { |d| File.directory?(d) } : []
  dirs.flat_map { |d| PathGlob.under(d, '*.json').sort[0...-1] }
end

def cmd_empty_versions
  doomed = doomed_versions
  if doomed.empty?
    puts t('cli.empty_versions_none')
    return
  end

  size = doomed.sum { |f| File.size(f) }
  return unless confirm_count('cli.empty_versions_confirm', count: doomed.length, size: size)

  doomed.each { |f| File.unlink(f) }
  puts t('cli.empty_versions_done', count: doomed.length, size: FileSize.human(size))
end

def cmd_empty(what)
  case what
  when 'trash' then cmd_empty_trash
  when 'versions' then cmd_empty_versions
  else abort t('cli.empty_what')
  end
end

# Every command ./blog.sh answers to: this dispatcher's and the four the
# shell front hands to scripts of their own.
KNOWN_COMMANDS = %w[add translate edit props delete restore empty publish schedule queue unpublish toot
                    bluesky rebuild preview list browse help version doctor check export stats].freeze

# The command a typo most likely meant, or nil when nothing is close: at
# most two edits away, and never more than half the word.
def nearest_command(typed)
  word = typed.to_s.downcase
  best = KNOWN_COMMANDS.map { |known| [edit_distance(word, known), known] }.min
  return nil unless best && best.first <= [2, word.length / 2].min && best.first.positive?

  best.last
end

def edit_distance(one, two)
  row = (0..two.length).to_a
  one.each_char.with_index(1) do |char, i|
    previous = row.dup
    row[0] = i
    two.each_char.with_index(1) do |other, j|
      row[j] = [previous[j] + 1, row[j - 1] + 1, previous[j - 1] + (char == other ? 0 : 1)].min
    end
  end
  row.last
end

def print_usage
  # The identity block above the usage: "what am I even running, and
  # where" is the first question of someone reading help on a server
  # with more than one install on it.
  puts SiteHeader.render
  puts
  puts t('cli.usage', recent_count: RECENT_LIST_COUNT)
end

# --- interactive wizard ---------------------------------------------

# [internal name for dispatch, menu label]. The menu lists ACTIVITIES,
# not every operation the engine has: publish, schedule, unpublish,
# delete and the announcement all happen to one post the author already
# has in hand, so they live in that post's properties dialog (and the
# draft dialog) rather than as five more entries here. The CLI commands
# for each still exist unchanged -- only the menu stopped listing them.
# `restore` stays: a post in trash is not reachable through the picker,
# so it genuinely needs its own way in.
WIZARD_MENU = [
  ['add', t('cli.wizard_menu_add')],
  ['post', t('cli.wizard_menu_post')],
  ['queue', t('cli.wizard_menu_queue')],
  ['browse', t('cli.wizard_menu_browse')],
  ['restore', t('cli.wizard_menu_restore')],
  ['rebuild', t('cli.wizard_menu_rebuild')]
].freeze

# The wizard's one post-shaped entry: pick a post, then choose between
# its text and its properties. Enter goes straight to the editor, so the
# common path costs a single extra keypress; the CLI pays nothing --
# `./blog.sh edit` skips this crossroads entirely and `props` is its own
# command.
def wizard_post_entry
  post_crossroads(pick_slug_interactively)
end

# The crossroads itself, reached from the wizard's post entry and from
# Enter in the archive browser -- both have a post in hand at that point
# and the same two things to do with it.
def post_crossroads(slug)
  path = find_post_path(slug)
  abort t('cli.post_not_found', slug: slug) unless path

  summary = post_summary(path)
  puts summary_row(summary) if summary
  puts
  # The third way is offered only where there is a language to offer: a
  # site that publishes one sees exactly the prompt it always saw.
  langs = other_languages
  prompt = case langs.size
           when 0 then t('cli.edit_what_prompt')
           when 1 then t('cli.edit_what_prompt_one', language: language_name(langs.first))
           else t('cli.edit_what_prompt_many')
           end
  # Enter edits, the offered default; Esc leaves. As Enter's twin it opened
  # the editor on the one key people press to back out.
  case Tui.key_choice(prompt, escape: :cancel)
  when '', 'e' then cmd_edit(slug)
  when 'v' then cmd_props(slug)
  when t('cli.translation_key')
    # Nothing to translate into means the key is not a key: a site that
    # publishes one language never had it on the prompt, and a letter that
    # does something invisible is worse than one that does nothing.
    # Backing out of here is :nothing -- the screen it came from comes back
    # without "press any key" under one word (#85).
    if langs.empty?
      backed_out
    else
      chosen = langs.size == 1 ? langs.first : pick_language_interactively(path, langs)
      chosen ? cmd_translate(slug, chosen) : backed_out
    end
  else
    backed_out
  end
end

# What backing out of the crossroads says. The screen wizard and the
# Archive repaint over it, so there it says nothing; a piped run, which
# repaints nothing, keeps the "Cancelled." it always printed (fleet over
# 1.12.1, W5).
def backed_out
  unless WIZARD_STATE[:running] || Tui.interactive?
    puts t('cli.cancelled')
    puts
  end
  :nothing
end

# Which language to write, when the site publishes more than one. The row
# says what is already there, in the three states `check --languages`
# prints: a language with words, one somebody started, one with nothing.
def pick_language_interactively(path, langs)
  post = begin
    JSON.parse(File.read(path, encoding: 'utf-8'))
  rescue StandardError
    {}
  end
  marks = { written: '✅', started: '◐', none: '·' }
  rows = langs.map do |lang|
    t('cli.language_row', mark: marks[language_state(post, lang)], name: language_name(lang),
                          state: t("cli.language_state_#{language_state(post, lang)}"))
  end
  index = properties_pick(rows, [t('cli.language_heading'), ''], t('cli.properties_hint'))
  index.nil? ? nil : langs[index]
end

def run_wizard_choice(command)
  case command
  when 'add' then cmd_add
  when 'post' then wizard_post_entry
  when 'queue' then cmd_queue
  when 'restore' then cmd_restore(pick_trash_interactively)
  when 'browse' then cmd_browse({})
  when 'rebuild' then cmd_rebuild
  end
# Plenty of cmd_*/pick_*_interactively paths end in `abort` (cancellation,
# "not found", an empty list...) -- correct behavior for a one-shot CLI, but
# here, uncaught, it would end the whole wizard instead of returning to the
# menu. `abort`/`exit` raise SystemExit, not StandardError, hence the
# explicit rescue.
# A picker left by Esc is the one abort with nothing to read (#85).
rescue PickCancelled
  :nothing
rescue SystemExit
  nil
end

# Which engine, which site, which domain. Lives in lib/site_header.rb so
# ./import.sh prints the identical block -- see the reasoning there.
def wizard_header
  SiteHeader.render
end

# The identity block, the question, the choices and the keys, as one frame.
# The identity is part of the frame rather than something printed once at
# startup: it answers "which blog am I even connected to?", which is the
# question of anyone who runs this against more than one site, and a frame
# that is repainted cannot lose it the way a scrolling screen did.
# Returns the rows and how many of them at the end are the keys, which the
# frame must not drop on a short window. The menu scrolls like the queue
# does rather than running off the bottom: six entries fit almost anywhere,
# but "almost" is what a split terminal on a laptop breaks.
def wizard_frame_lines(selected, offset, window)
  lines = wizard_header.to_s.chomp.lines.map(&:chomp)
  lines << ''
  lines << t('cli.wizard_prompt_action')
  lines << ''
  WIZARD_MENU[offset, window].to_a.each_with_index do |(_, desc), i|
    lines << if (offset + i) == selected
               Tui.paint("› #{Tui.truncate_to_width(Tui.strip_ansi(desc), Tui.term_width - 2)}", :invert)
             else
               "  #{Tui.truncate_ansi(desc, Tui.term_width - 2)}"
             end
  end
  lines << ''
  hint = Tui.paint(t('cli.wizard_menu_hint', count: WIZARD_MENU.size), :dim)
  keys = Tui.fold_prompt(hint, Tui.term_width).lines.map(&:chomp)
  [lines + keys, keys.size + 1]
end

def run_wizard_screen
  selected = 0
  offset = 0
  WIZARD_STATE[:running] = true
  Tui.screen do |screen|
    loop do
      # Three rows of identity, two blanks, the question, the blank above
      # the keys and the keys themselves: what is left is the menu.
      window = [WIZARD_MENU.size, [Tui.term_height - 9, 2].max].min
      offset = Tui.clamp_offset(selected, offset, window, WIZARD_MENU.size)
      lines, keep = wizard_frame_lines(selected, offset, window)
      screen.paint(lines, keep_last: keep)
      key = screen.key
      chosen = nil

      case key
      when :resize then next
      when :up then selected = (selected - 1) % WIZARD_MENU.size
      when :down then selected = (selected + 1) % WIZARD_MENU.size
      when :home then selected = 0
      when :end then selected = WIZARD_MENU.size - 1
      when :enter then chosen = selected
      when :escape then break
      when String
        # Esc is the only way out (#64). 0 used to leave too, as it goes back
        # in every other menu -- but here back is out, and a 0 pressed to see
        # what it does closed ./blog.sh without a word; q did the same, the
        # one screen left where q was a second Esc. Both are no key here now,
        # like a digit past the last row. A piped run keeps its "0) exit":
        # it has no Esc.
        #
        # Quick select keeps working, and moves the cursor as it goes, so
        # the frame under the action names the same row the digit chose.
        if key =~ /\A[1-9]\z/ && key.to_i <= WIZARD_MENU.size
          selected = key.to_i - 1
          chosen = selected
        end
      end
      next if chosen.nil?

      # The chosen action gets the terminal: some of them are screens of
      # their own (the queue), some print more than a frame can hold (a
      # build). Either way the wizard's frame comes back afterwards.
      screen.leave(t('cli.wizard_continue_prompt')) { run_wizard_choice(WIZARD_MENU[chosen].first) }
    end
  end
  WIZARD_STATE[:running] = false
  # A blank line to sit on the way out, so the shell prompt does not land
  # flush against the last frame. It takes two: Tui.frame ends its last row
  # without a newline, so the first only closes that row -- one alone left
  # the shell prompt on the line immediately under the keys.
  puts
  puts
end

def run_wizard
  # In a terminal the wizard is a screen that stays put (digits still work
  # as quick select, Esc exits). Piped input keeps the numbered prompt.
  if Tui.interactive?
    run_wizard_screen
    return
  end

  puts wizard_header
  loop do
    puts
    puts t('cli.wizard_prompt_action')
    puts
    WIZARD_MENU.each_with_index { |(_, desc), i| puts "  #{i + 1}) #{desc}" }
    puts "  #{t('cli.wizard_exit_option')}"
    puts
    print t('cli.wizard_choice_prompt')
    choice = $stdin.gets&.strip.to_s
    puts

    break if choice.empty? || choice == '0'

    index = choice.to_i - 1
    unless choice =~ /\A\d+\z/ && (0...WIZARD_MENU.size).cover?(index)
      puts t('cli.wizard_unknown_choice')
      next
    end

    run_wizard_choice(WIZARD_MENU[index].first)
  end
end

# --- CLI dispatch ----------------------------------------------------------

# `--name value` or `--name=value`, taken out of ARGV; nil when absent. A
# name with nothing after it is refused rather than read as nothing.
# ⚠️ Through utf8, for the reason the list filters go through it: ARGV
# arrives in the encoding the ENVIRONMENT declares, and with LANG unset --
# docker exec, cron, the forced command a phone's key runs -- that is
# ASCII-8BIT. A series called Procházky then reached JSON.generate as
# binary and a rename to "Venku a dál" died in unicode_normalize.
def option_value!(name)
  value = ARGV.find { |arg| arg.start_with?("#{name}=") }&.delete_prefix("#{name}=")
  ARGV.reject! { |arg| arg.start_with?("#{name}=") }
  if value.nil? && (index = ARGV.index(name))
    value = ARGV[index + 1]
    abort t('cli.option_needs_value', option: name) if value.nil? || value.start_with?('--')
    ARGV.slice!(index, 2)
  end
  value && utf8(value)
end

# `--set key=value`, as many times as it is said.
def option_values!(name)
  values = []
  while (value = option_value!(name))
    values << value
  end
  values
end

# Every word of the command line, labelled as what it is (utf8 above says
# why the label is wrong with no LANG). Done once, here, because it was
# being done value by value -- the values of options got it, and a slug
# given as a bare word did not. Since the door for programs lets a slug in
# any alphabet through, that was a post named `žába` deleted and the
# answer a crash about encodings, and a draft named `čaj` that could be
# neither scheduled nor published from an app.
ARGV.map! { |word| utf8(word) }

command = ARGV.shift

# `help` and `version` are the two commands a fresh (or broken) install
# must be able to answer before any config exists -- SiteConfig.get above
# degrades to defaults for them, and "which version is this?" is asked
# precisely when something else is already wrong. Everything else -- the
# wizard included -- still requires config/site.yml, and asking for it here
# keeps the abort message as the first thing said.
SiteConfig.data unless ['help', '--help', '-h', 'version', '--version', '-v'].include?(command)

# Every screen-bound command opens with the identity block -- which
# engine, which site, which mode. The wizard prints (and after every
# clear reprints) its own copy, `version`'s output IS the identity,
# help puts it above the usage, and a piped stdout gets data only:
# `./blog.sh list | wc -l` must keep counting posts, not banner lines.
HEADER_MODES = %w[add edit translate props publish unpublish schedule queue delete
                  restore toot bluesky rebuild preview list browse].freeze
# ⚠️ ...and neither does a run that promised its whole output would be
# one JSON object. The tty guard above reads as "a person is watching",
# and with --json a person may well be watching -- while a script reads
# what scrolls past. The banner went out ahead of the object and the
# answer did not parse, on exactly the terminals (ssh -t, tmux) somebody
# would try the flag on first.
if HEADER_MODES.include?(command) && $stdout.tty? && !ARGV.include?('--json')
  puts SiteHeader.render(extra: t('cli.header_mode', mode: command))
  puts
end

# Ctrl+C in a raw-mode screen arrives as a byte, and Tui.read_key turns it
# back into an Interrupt. setup.sh, style.sh and import.sh each catch it;
# this dispatcher did not, so leaving any screen of ./blog.sh that way
# printed a backtrace and died on signal 2 (#54). One catch here covers
# every screen, since they all come through this one place. 130 is what a
# shell reports for a run stopped by Ctrl+C, and it is what the wizards say.
begin
  if command.nil?
    run_wizard
  else
    case command
    when 'drafts'
      # Read-only and quick: what the phone asks for when it opens a draft
      # (the apps through scripts/remote.sh; scripts/receive.sh answers
      # drafts.txt with it too), and a plain list without --json.
      json = !ARGV.delete('--json').nil?
      unknown = ARGV.find { |arg| arg.start_with?('--') }
      abort t('cli.drafts_unknown_option', option: unknown) if unknown
      cmd_drafts(json: json, slug: take_slug(ARGV.shift))
    when 'add'
      # Read here rather than inside cmd_add, the way `rebuild` reads --full:
      # the dispatcher is where this file turns a command line into
      # arguments, and the wizard calls cmd_add with none.
      json = !ARGV.delete('--json').nil?
      # --untrusted says the markdown did not come from somebody with a
      # shell. Everything an author at their own desk may do -- naming any
      # path on the machine in a picture reference -- stops being allowed,
      # because over a wire that is how a stranger reads /etc/passwd into a
      # post. The receiver (scripts/receive.sh) passes it always.
      untrusted = !ARGV.delete('--untrusted').nil?
      # Before the shift, so a mistyped flag is refused instead of being
      # taken for the name of a file to read (and reported as "no such
      # file: --yes", which sends the reader looking in the wrong place).
      unknown = ARGV.find { |arg| arg.start_with?('--') }
      abort t('cli.add_unknown_option', option: unknown) if unknown
      file = ARGV.shift
      # One file, one post. A second name was shifted off into nothing: the
      # run wrote the first, said not a word about the rest, and exited 0 --
      # so a script looping wrongly lost posts it believed it had made.
      abort t('cli.add_extra_arguments', extra: ARGV.join(', ')) unless ARGV.empty?

      if file
        add_from_file(file, json: json, confined: untrusted)
      else
        # There is nothing to print as JSON when the post is still being
        # typed, and an editor session that ends by printing a machine's
        # answer would be a promise this cannot keep.
        abort t('cli.add_json_needs_file') if json

        cmd_add
      end
    when 'translate'
      # `--lang de`, or the second word: a translation is always OF a post
      # INTO a language, so both are required and neither has a default.
      args = ARGV.dup
      json = !args.delete('--json').nil?
      auto = !args.delete('--auto').nil?
      force = !args.delete('--force').nil?
      # Under --json a mistake in the words is an answer like any other: an
      # object and a zero, not prose on a stderr a phone's shortcut throws
      # away (fleet over 1.12, 02/7).
      stop = lambda do |code, message|
        abort message unless json

        puts JSON.generate('ok' => false, 'error' => code, 'message' => message.to_s.strip)
        exit 0
      end
      lang = args.find { |arg| arg.start_with?('--lang=') }&.delete_prefix('--lang=')
      args.reject! { |arg| arg.start_with?('--lang=') }
      if lang.nil? && (at = args.index('--lang'))
        lang = args[at + 1]
        args.slice!(at, 2)
      end
      stop.call('needs_slug', t('cli.translate_json_needs_slug')) if json && (args.empty? || args.first.to_s.start_with?('--'))
      slug = take_slug(args.shift || (auto ? newest_published_slug : pick_slug_interactively))
      stop.call('not_found', t('cli.auto_no_post')) if auto && slug.to_s.empty?
      lang ||= args.shift unless args.first.to_s.start_with?('--')
      # 🪤 Whatever is still here was not asked for: a typo in `--lang`, a
      # second `--lang`, a stray word. Swallowing it silently is how a
      # translation ends up in a language nobody typed -- and the one
      # message that came out named the typo as the language, which sent
      # the reader to site.locales to add it.
      stop.call('unknown_args', t('cli.translate_unknown_args', args: args.join(' '))) unless args.empty?
      lang = nil if lang.to_s.start_with?('--')
      if lang.to_s.strip.empty?
        # Named from what THIS site publishes: the sentence used to say
        # `--lang de` to everybody, and on a site in Czech and English
        # following it was answered "this site does not publish de".
        own = SiteConfig.get('site', 'lang', default: 'en').to_s
        others = Array(SiteConfig.get('site', 'locales', default: nil)).map { |code| code.to_s.strip }
        others = others.reject { |code| code.empty? || code == own }.uniq
        stop.call('no_locales', t('cli.translate_needs_locales')) if others.empty?
        stop.call('needs_language', t('cli.translate_needs_language', lang: others.first, langs: others.join(', ')))
      end
      if auto
        json ? translate_auto_as_json(slug, lang.to_s.strip, force: force) : cmd_translate_auto(slug, lang.to_s.strip, force: force)
      else
        stop.call('force_needs_auto', t('cli.translate_force_needs_auto')) if force
        json ? translate_as_json(slug, lang.to_s.strip) : cmd_translate(slug, lang.to_s.strip)
      end
    when 'edit'
      json = !ARGV.delete('--json').nil?
      unknown = ARGV.find { |arg| arg.start_with?('--') }
      abort t('cli.edit_unknown_option', option: unknown) if unknown
      if json
        # The text as the editor would open it, handed out for a program
        # to edit elsewhere and send back as a file saying `edits:`.
        abort t('cli.edit_json_needs_slug') if ARGV.empty?

        cmd_edit_json(take_slug(ARGV.shift))
      else
        slug = take_slug(ARGV.shift || pick_slug_interactively)
        cmd_edit(slug)
      end
    when 'props'
      json = !ARGV.delete('--json').nil?
      yes = !ARGV.delete('--yes').nil?
      rebuild = !ARGV.delete('--rebuild').nil?
      versions = !ARGV.delete('--versions').nil?
      sets = option_values!('--set')
      drop = option_value!('--drop-address')
      said_kind = ARGV.count { |arg| arg == '--kind' || arg.start_with?('--kind=') }
      kind = option_value!('--kind')
      rename = option_value!('--rename')
      restore = option_value!('--restore-version')
      unknown = ARGV.find { |arg| arg.start_with?('--') }
      abort t('cli.props_unknown_option', option: unknown) if unknown
      # --kind belongs to --drop-address, and is said once. Under --json
      # these are refusals with a code: "Unknown option" in prose was
      # engine_failed to the program that said --kind (third fleet,
      # 10. 10. 2026).
      misused = if said_kind > 1 then ['kind_once', t('cli.props_kind_once')]
                elsif kind && drop.nil? then ['kind_needs_drop', t('cli.props_kind_needs_drop')]
                end
      if misused
        answer_json { refuse(*misused) } if json
        abort misused.last
      end
      # One key of the screen per call, the way one keypress does one thing.
      actions = [sets.any?, !drop.nil?, !rename.nil?, versions, !restore.nil?].count(true)
      abort t('cli.props_one_action') if actions > 1
      if json
        # An object for an answer means nobody is watching, and the picker
        # this skips is the only thing that would ask.
        abort t('cli.props_json_needs_slug') if ARGV.empty?

        slug = take_slug(ARGV.shift)
        if sets.any?
          props_set_as_json(slug, sets: sets, rebuild: rebuild)
        elsif drop
          props_drop_address_as_json(slug, drop, rebuild: rebuild, kind: kind)
        elsif rename
          # The screen confirms a rename with a key; a program says --yes.
          abort t('cli.props_rename_needs_yes') unless yes

          rename_as_json(slug, rename, rebuild: rebuild)
        elsif versions
          versions_as_json(slug)
        elsif restore
          abort t('cli.props_restore_needs_yes') unless yes

          restore_version_as_json(slug, restore)
        else
          cmd_props_json(slug)
        end
      else
        # The screen's keys answer these at the terminal.
        abort t('cli.props_flags_need_json') if actions.positive? || yes || rebuild

        slug = take_slug(ARGV.shift || pick_slug_interactively)
        cmd_props(slug)
      end
    when 'delete'
      json = !ARGV.delete('--json').nil?
      yes = !ARGV.delete('--yes').nil?
      rebuild = !ARGV.delete('--rebuild').nil?
      unknown = ARGV.find { |arg| arg.start_with?('--') }
      abort t('cli.delete_unknown_option', option: unknown) if unknown
      if json
        abort t('cli.delete_json_needs_yes') if !yes || ARGV.empty?

        delete_as_json(take_slug(ARGV.shift), rebuild: rebuild)
      else
        abort t('cli.delete_yes_needs_json') if yes || rebuild

        slug = take_slug(ARGV.shift || pick_slug_interactively)
        cmd_delete(slug)
      end
    when 'restore'
      json = !ARGV.delete('--json').nil?
      rebuild = !ARGV.delete('--rebuild').nil?
      unknown = ARGV.find { |arg| arg.start_with?('--') }
      abort t('cli.restore_unknown_option', option: unknown) if unknown
      if json
        # Without a slug the terminal offers what is in the trash; a
        # program is handed the same list.
        ARGV.empty? ? trash_as_json : restore_as_json(take_slug(ARGV.shift), rebuild: rebuild)
      else
        abort t('cli.restore_rebuild_needs_json') if rebuild

        slug = take_slug(ARGV.shift || pick_trash_interactively)
        cmd_restore(slug)
      end
    when 'empty'
      json = !ARGV.delete('--json').nil?
      yes = !ARGV.delete('--yes').nil?
      unknown = ARGV.find { |arg| arg.start_with?('--') }
      abort t('cli.empty_unknown_option', option: unknown) if unknown
      if json
        empty_as_json(ARGV.shift.to_s, yes: yes)
      else
        abort t('cli.empty_yes_needs_json') if yes

        cmd_empty(ARGV.shift)
      end
    when 'publish'
      yes = !ARGV.delete('--yes').nil?
      announce = ARGV.delete('--no-announce').nil?
      json = !ARGV.delete('--json').nil?
      allow_partial = !ARGV.delete('--allow-partial').nil?
      compact = !ARGV.delete('--compact').nil?
      unknown = ARGV.find { |arg| arg.start_with?('--') }
      abort t('cli.publish_unknown_option', option: unknown) if unknown
      # An object for an answer means nobody is watching, and the dialog
      # this skips is the only thing that would ask.
      abort t('cli.publish_json_needs_yes') if json && !yes
      # The queue screen asks this question after [p]; the flag answers it
      # for a program, and only there.
      abort t('cli.publish_compact_needs_json') if compact && !json
      # --no-announce on its own still shows the dialog; it only says what
      # [p] must not do when it gets there. Refusing the combination would
      # be refusing "let me look first, and keep it off Mastodon".
      slug = ARGV.shift
      # ⚠️ --yes has to name its post. Without a slug this fell into the
      # draft picker and then published WITHOUT the dialog -- so one Enter
      # over a highlighted row published a post and announced it, with no
      # preview and no confirmation anywhere in between. The picker is for
      # people who are about to be shown what they picked.
      abort t('cli.publish_yes_needs_slug') if yes && slug.nil?

      slug = take_slug(slug || pick_draft_interactively)
      cmd_publish(slug, yes: yes, announce: announce, json: json, allow_partial: allow_partial, compact: compact)
    when 'schedule'
      allow_partial = !ARGV.delete('--allow-partial').nil?
      json = !ARGV.delete('--json').nil?
      cancel = !ARGV.delete('--cancel').nil?
      compact = !ARGV.delete('--compact').nil?
      # `--at <time>` or `--at=<time>`: the date the dialog would ask for.
      at = option_value!('--at')
      unknown = ARGV.find { |arg| arg.start_with?('--') }
      abort t('cli.schedule_unknown_option', option: unknown) if unknown
      # The date, the cancellation and the shift are answers to questions
      # the dialog asks; without --json the dialog is there to ask them.
      abort t('cli.schedule_flags_need_json') if (at || cancel || compact) && !json
      if json
        abort t('cli.schedule_json_needs_slug') if ARGV.empty?

        schedule_as_json(take_slug(ARGV.shift), at: at, cancel: cancel, compact: compact, allow_partial: allow_partial)
      else
        slug = take_slug(ARGV.shift || pick_draft_interactively)
        cmd_schedule(slug, allow_partial: allow_partial)
      end
    when 'queue'
      json = !ARGV.delete('--json').nil?
      up = option_value!('--up')
      down = option_value!('--down')
      move = option_value!('--move')
      to = option_value!('--to')
      abort t('cli.queue_unknown_option', option: ARGV.first) unless ARGV.empty?
      moves = [up, down, move].compact
      abort t('cli.queue_one_move') if moves.size > 1
      abort t('cli.queue_flags_need_json') if (moves.any? || to) && !json
      if up
        queue_move_as_json(:up, up, nil)
      elsif down
        queue_move_as_json(:down, down, nil)
      elsif move
        abort t('cli.queue_to_missing') if to.nil?

        queue_move_as_json(:move, move, to)
      elsif json
        queue_as_json
      else
        cmd_queue
      end
    when 'unpublish'
      json = !ARGV.delete('--json').nil?
      yes = !ARGV.delete('--yes').nil?
      unknown = ARGV.find { |arg| arg.start_with?('--') }
      abort t('cli.unpublish_unknown_option', option: unknown) if unknown
      if json
        # The typed slug is the whole confirmation; a program types it as
        # a flag and names the post, or the dialog is there to ask.
        abort t('cli.unpublish_json_needs_yes') if !yes || ARGV.empty?

        unpublish_as_json(take_slug(ARGV.shift))
      else
        abort t('cli.unpublish_yes_needs_json') if yes

        slug = take_slug(ARGV.shift || pick_published_interactively)
        cmd_unpublish(slug)
      end
    when 'toot', 'bluesky'
      json = !ARGV.delete('--json').nil?
      force = !ARGV.delete('--force').nil?
      unknown = ARGV.find { |arg| arg.start_with?('--') }
      abort t('cli.toot_unknown_option', option: unknown, command: command) if unknown
      if json
        abort t('cli.toot_json_needs_slug', command: command) if ARGV.empty?

        announce_as_json(take_slug(ARGV.shift), command == 'toot' ? :mastodon : :bluesky, force: force)
      else
        # "This post is old -- announce it anyway?" is asked at the terminal.
        abort t('cli.toot_force_needs_json', command: command) if force

        slug = take_slug(ARGV.shift || pick_published_interactively)
        command == 'toot' ? cmd_toot(slug) : cmd_bluesky(slug)
      end
    when 'rebuild'
      # Read here rather than inside cmd_rebuild, the way `list` and `browse`
      # read their filters: the dispatcher is where this file turns a command
      # line into arguments, and the wizard calls cmd_rebuild with none.
      #
      # Only the switches it has. `rebuild --help` used to build and deploy
      # the site, and `rebuild --force` -- which the deploy's own guard
      # tells you to run -- was taken for nothing and stopped again on the
      # same guard: any word was accepted and all but --full ignored.
      # `&`, not Array#intersect? -- that is Ruby 3.1, and Ubuntu 22.04's
      # ruby-full is 3.0: every `rebuild` died on it (newcomer trial).
      if (ARGV & %w[--help -h]).any?
        print_usage
        exit 0
      end
      unknown = ARGV.reject { |arg| %w[--full --force --json].include?(arg) }
      abort t('cli.rebuild_unknown_option', option: unknown.join(' ')) unless unknown.empty?
      if ARGV.include?('--json')
        rebuild_as_json(full: ARGV.include?('--full'), force: ARGV.include?('--force'))
      else
        cmd_rebuild(full: ARGV.include?('--full'), force: ARGV.include?('--force'))
      end
    when 'preview'
      # A local static server over the build output -- the quickest way to
      # look at the site before deploying anywhere.
      unless Dir.exist?(File.join(ROOT, 'public.nosync'))
        abort t('cli.preview_missing_public')
      end
      # "preview draft" is a thing somebody types, and to_i turned it into
      # port 0 -- the system then handed out a random port and the line on
      # screen said http://localhost:0/, which is not where it is listening.
      asked = ARGV.shift || '8000'
      abort t('cli.preview_bad_port', value: asked) unless asked.match?(/\A\d{1,5}\z/) && asked.to_i.between?(1, 65_535)

      port = asked.to_i
      # Taken BEFORE the line that says where it is served: a port that
      # something already holds is the commonest way this fails (a preview
      # left running in another window), and it used to be answered with
      # "Serving ... at http://localhost:8000/" and a stack trace.
      server = begin
        PreviewServer.listen(port)
      rescue Errno::EADDRINUSE
        abort t('cli.preview_port_taken', port: port, other: port < 65_535 ? port + 1 : 8000)
      rescue Errno::EACCES, Errno::EPERM
        abort t('cli.preview_port_denied', port: port)
      end
      puts t('cli.preview_serving', url: "http://localhost:#{port}/")
      # The serve loop below blocks forever -- with stdout piped (not a TTY)
      # the URL line would sit in the buffer the whole time, so push it out.
      $stdout.flush
      PreviewServer.serve(File.join(ROOT, 'public.nosync'), port, server: server)
    when 'list', 'browse'
      filters = {}
      # A filter's value is taken after `=` or as the next word: `--tag
      # cats` used to be read as a switch with nothing after it and a word
      # nobody asked about, and answered with the WHOLE archive -- ok: true
      # to a program that had asked for one tag. And a word this command
      # has no use for is said, not swallowed.
      words = ARGV.dup
      ARGV.clear
      until words.empty?
        word = words.shift
        if %w[--type --tag --search].include?(word)
          abort t('cli.list_needs_value', option: word) if words.empty? || words.first.start_with?('--')
          word = "#{word}=#{words.shift}"
        end
        # ...and `--tag=` is a filter with nothing after it too, written
        # the other way: it answered with the whole archive, as `--tag`
        # alone once did. (`--search=` is not among them: an empty query
        # matches nothing and is said back, which is an answer.)
        abort t('cli.list_needs_value', option: word.chomp('=')) if %w[--type= --tag=].include?(word)
        abort t('cli.list_unknown_option', option: utf8(word)) unless word.match?(/\A--(type|tag|search)=/m) || %w[--drafts --json].include?(word)
        ARGV << word
      end
      ARGV.each do |arg|
        # ⚠️ force_encoding, because ARGV arrives in the encoding the
        # ENVIRONMENT declares -- and with LANG unset that is ASCII-8BIT.
        # LANG unset is not exotic: it is `docker exec` without -e LANG,
        # which is how this engine is operated, and it is cron, systemd and
        # launchd. `browse --tag=kočky` then reached Slug.fold, whose
        # unicode_normalize refuses a binary string, and the terminal died
        # with a stack trace; down a pipe the comparison is a plain downcase
        # that does not raise, so it quietly matched nothing instead. The
        # bytes are UTF-8 either way -- only the label on them was wrong.
        filters[:type] = utf8(Regexp.last_match(1)) if arg =~ /\A--type=(.+)\z/
        filters[:tag] = utf8(Regexp.last_match(1)) if arg =~ /\A--tag=(.+)\z/
        filters[:search] = utf8(Regexp.last_match(1)) if arg =~ /\A--search=(.*)\z/m
        filters[:drafts] = true if arg == '--drafts'
        filters[:json] = true if arg == '--json'
      end
      # Same filters, two ways to read the answer: `list` prints it,
      # `browse` puts you inside it. Down a pipe they are the same command,
      # because a screen you can't press keys in is just a list.
      # ...and with --json they are the same command everywhere, because
      # an object is not something a screen can be opened over.
      command == 'browse' && !filters[:json] ? cmd_browse(filters) : cmd_list(filters)
    when 'help'
      print_usage
    when 'version', '--version', '-v'
      puts "blog.sh #{BlogSh::VERSION}"
    else
      # Not the whole usage: 43 lines scrolled a mistyped `publsh` off the
      # screen without ever saying the command does not exist. One line
      # that does, the nearest real command if there is one, and where the
      # full list is.
      warn t('cli.unknown_command', command: command)
      nearest = nearest_command(command)
      warn t('cli.unknown_command_nearest', command: nearest) if nearest
      warn t('cli.unknown_command_help')
      exit 1
    end
  end
rescue Interrupt
  puts
  puts t('cli.interrupted')
  exit 130
end
