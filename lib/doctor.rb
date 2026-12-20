# frozen_string_literal: true

require 'json'
require 'yaml'
# Time.parse, for the queue's dates and the scheduler's heartbeat. Named
# here rather than inherited: it used to arrive through a require that had
# to be removed (see below), and without it the queue read as empty --
# silently, because the rescue that guards a malformed date swallowed the
# NoMethodError just as happily.
require 'time'
require_relative 'site_config'
require_relative 'yaml_compat'
require_relative 'icons'
require_relative 'i18n'
require_relative 'media_dimensions'
require_relative 'exif_location'
require_relative 'embed'
require_relative 'social_icons'
require_relative 'share_targets'
require_relative 'deploy_backend'
require_relative 'slug'
require_relative 'account_id'
require_relative 'forge_address'
require_relative 'path_glob'
require_relative 'file_size'
# For the one thing doctor cannot answer from config alone: whether a
# menu entry points at an address this archive produces. Sharing the
# set with check rather than building a second one is the point --
# two diagnostics disagreeing about what the build makes is worse than
# one of them staying quiet.
require_relative 'checker'
# The translator's settings are read the way the translator reads them, by the
# same code: two readings of one setting is how a doctor and an engine disagree.
require_relative 'auto_translate'
require_relative 'ruby_support'
# NOT require_relative 'publishing': it pulls in the posters, which read
# SiteConfig at LOAD time -- and this is the one command that has to run
# on a config nothing else can load. Requiring it put the raw Psych
# backtrace back on an unreadable site.yml, which is the failure doctor
# exists to explain. The two paths it needs are rebuilt from ROOT here
# instead; they are one File.join each, and this file already owns ROOT.

# lib/doctor.rb -- reads whatever configuration is on disk and says, in
# whole sentences, what is wrong with it.
#
# The failure this exists for is not "the engine has a bug". It is "I
# edited the YAML, it broke, and the message tells me about a line number
# in a file I didn't know existed". Every abort in the engine is correct
# where it stands -- the build cannot proceed on a config with two
# comment networks -- but each one only reports the FIRST thing wrong,
# from wherever the code happened to notice, and says nothing about the
# five other things waiting behind it. Doctor reports all of them at once,
# before anything is built or deployed.
#
# Two rules it lives by. It never aborts: a config so broken that YAML
# won't parse is the case it most needs to survive, so it reads the file
# itself rather than going through SiteConfig (whose fetch/apply_timezone
# abort by design, and rightly). And it is offline by default -- a
# diagnostic that hangs on a dead host is worse than no diagnostic --
# with network checks behind --online for when the question really is
# "does this token still work".
#
# Findings are data, not printing: the same checks back the setup wizard,
# which asks about one section at a time and wants the findings for that
# section only.
module Doctor
  ROOT = File.expand_path('..', __dir__)
  SITE_YML = File.join(ROOT, 'config', 'site.yml')
  ENV_SH = File.join(ROOT, 'env.sh')

  # Endless method definitions would read better here and are wrong here:
  # the engine's floor is Ruby 2.7 (see site_config.rb) and they arrived
  # in 3.0.
  # `kind` says which check a finding came from -- `trash`, `scheduler`,
  # `banner` -- for a reader that is a program: the sentence is in the
  # site's language and written for a person, and a program that wants to
  # lead somebody from "the trash holds 12 posts" to the trash has nothing
  # in it to go by. Named after the area and not after the single problem:
  # there are a hundred and forty places a finding is made here, and
  # nothing yet that would read them apart.
  Finding = Struct.new(:level, :text, :fix, :kind, keyword_init: true) do
    def error?
      level == :error
    end

    def warn?
      level == :warn
    end
  end

  # The values the shipped template carries so a fresh clone renders
  # before anything has been filled in. Live on a real site they mean the
  # opposite -- nobody got round to this one -- so they are worth naming
  # even though every one of them is technically valid config.
  #
  # mastodon.instance's "mastodon.social" is deliberately NOT here: it is
  # the template's placeholder AND the largest real instance, so flagging
  # it would cry wolf at the people most likely to be right.
  # The footer headings ("Links", "Find me on") are deliberately not
  # here either, for the same reason as mastodon.social: they are
  # placeholder AND perfectly good answers, so an English site keeping
  # them is more likely right than stale. The copyright line is not --
  # nobody's real copyright reads "All rights reserved" with no name.
  PLACEHOLDERS = {
    %w[site title] => 'Your Name - personal web/log',
    %w[site short_name] => 'YOURSITE',
    %w[site description] => 'Personal web/log of Your Name',
    %w[site author] => 'Your Name',
    %w[banner alt] => 'Your Site',
    %w[footer note_heading] => 'Found something here?',
    %w[footer copyright] => 'All rights reserved &copy; 2026'
  }.freeze

  COLOR_KEYS = %w[bg text meta_text accent nav_bg border pill_bg].freeze
  HEX = /\A#(\h{3}|\h{6})\z/

  # Which env.sh values each deploy backend needs before it can ship
  # anything. DeployBackend's own `configured?` answers yes/no; this names
  # the variable, which is the part a person can act on.
  #
  # Kept here rather than on the backends because it is doctor's business
  # to be specific, not theirs -- but that does mean a backend which grows
  # a new required value needs a line here too.
  BACKEND_VALUES = {
    # The sign-in is added below: it is either of two pairs.
    'surfer' => %w[SURFER_URL],
    'local' => %w[DEPLOY_TARGET_DIR],
    'rsync' => %w[RSYNC_TARGET],
    'git' => %w[GIT_PAGES_REMOTE],
    'rclone' => %w[RCLONE_TARGET],
    'sftp' => %w[SFTP_TARGET]
  }.freeze

  # The program each backend shells out to. Surfer talks HTTP from Ruby and
  # local copies files, so neither needs one. Without the program every
  # deploy fails with the shell's "command not found" -- after the build,
  # in cron output nobody reads, which is exactly what doctor is for.
  BACKEND_PROGRAMS = {
    'rsync' => 'rsync',
    'rclone' => 'rclone',
    'sftp' => 'sftp',
    'git' => 'git'
  }.freeze

  module_function

  def t(key, **vars)
    I18n.t("doctor.#{key}", **vars)
  end

  def ok(text)
    Finding.new(level: :ok, text: text)
  end

  def warn(text, fix = nil)
    Finding.new(level: :warn, text: text, fix: fix)
  end

  def error(text, fix = nil)
    Finding.new(level: :error, text: text, fix: fix)
  end

  # Runs everything and returns the findings in reading order: the files
  # first (nothing else can be judged without them), then identity,
  # network, appearance, deploy.
  def run(online: false, root: ROOT)
    findings = []
    # First: it holds whatever the config says, and a site.yml that cannot
    # be read returns before the rest is asked.
    findings.concat(of(:ruby, check_ruby))
    findings.concat(of(:env_sh, check_env_sh(root)))

    data, parse_findings = load_site_yml(root)
    findings.concat(of(:site_yml, parse_findings))
    return findings unless data

    findings.concat(of(:language_yml, check_language_yml(root, data)))
    findings.concat(of(:identity, check_identity(data)))
    findings.concat(of(:placeholders, check_placeholders(data)))
    findings.concat(of(:locale, check_locale(data)))
    findings.concat(of(:timezone, check_timezone(data)))
    findings.concat(of(:network, check_network(data)))
    findings.concat(of(:banner, check_banner(data, root)))
    findings.concat(of(:colors, check_colors(data)))
    findings.concat(of(:fonts, check_fonts(data, root)))
    findings.concat(of(:extra_css, check_extra_css(data, root)))
    findings.concat(of(:nav, check_nav(data, root)))
    findings.concat(of(:chrome_shapes, check_chrome_shapes(data)))
    findings.concat(of(:sidebar, check_sidebar(data)))
    findings.concat(of(:widgets, check_widgets(data)))
    findings.concat(of(:on_this_day, check_on_this_day(data)))
    findings.concat(of(:publishing, check_publishing(data)))
    findings.concat(of(:scheduler, check_scheduler))
    findings.concat(of(:deploy_pending, check_deploy_pending))
    findings.concat(of(:announce_pending, check_announce_pending(data)))
    findings.concat(of(:translator, check_translator))
    findings.concat(of(:editor, check_editor))
    findings.concat(of(:media_location, check_media_location(root)))
    findings.concat(of(:tag_icons, check_tag_icons(data)))
    findings.concat(of(:social_icons, check_social_icons(data)))
    findings.concat(of(:share, check_share(data)))
    findings.concat(of(:retired_keys, check_retired_keys(data)))
    findings.concat(of(:series_index, check_series_index(data)))
    findings.concat(of(:skin, check_skin(data, root)))
    findings.concat(of(:trash, check_trash(root)))
    findings.concat(of(:pairing, check_pairing(root)))
    findings.concat(of(:deploy, check_deploy(root)))
    findings.concat(of(:deploy_keep, check_deploy_keep(data)))
    findings.concat(of(:online, check_online(data, root))) if online
    findings.concat(of(:engine_update, check_engine_update(root))) if online
    findings
  end

  # Every finding of one check carries that check's name. Stamped here,
  # where the checks are called, rather than at each of the places a
  # finding is made: a check added to the list above is named by being
  # added, and none can be forgotten.
  def of(kind, findings)
    findings.each { |finding| finding.kind ||= kind }
  end

  def dig(data, *keys)
    keys.reduce(data) { |acc, k| acc.is_a?(Hash) ? acc[k] : nil }
  end

  # --- files ---------------------------------------------------------

  # A missing env.sh is not an error: the whole point of the documented
  # "an unedited copy is enough to try things out locally" is that the
  # engine runs without one. A world-readable one holding a live token is
  # a different matter.
  def check_env_sh(root)
    path = File.join(root, 'env.sh')
    return [warn(t('env_missing'), t('env_missing_fix'))] unless File.exist?(path)

    mode = File.stat(path).mode & 0o777
    return [ok(t('env_ok'))] if mode == 0o600

    [warn(t('env_mode', mode: format('%o', mode)), t('env_mode_fix'))]
  end

  # The parse error is the one message that has to carry a line number:
  # "did not find expected key at line 42 column 3" is the whole answer to
  # the most common way a hand-edited config breaks, and Psych already
  # says it.
  def load_site_yml(root)
    path = File.join(root, 'config', 'site.yml')
    return [nil, [error(t('site_yml_missing'), t('site_yml_missing_fix'))]] unless File.exist?(path)

    begin
      data = YAML.load_file(path, aliases: true)
    rescue ArgumentError
      data = begin
        YAML.load_file(path)
      rescue Psych::SyntaxError => e
        return [nil, [error(t('site_yml_syntax', message: e.problem.to_s), yaml_syntax_fix(e, path))]]
      rescue SystemCallError => e
        return [nil, [error(t('site_yml_unreadable', message: e.message), t('site_yml_unreadable_fix'))]]
      end
    rescue Psych::SyntaxError => e
      return [nil, [error(t('site_yml_syntax', message: e.problem.to_s), yaml_syntax_fix(e, path))]]
    rescue SystemCallError => e
      # A file that exists but cannot be OPENED -- wrong permissions after
      # a root-run wizard is the usual story. The one command whose whole
      # job is diagnosis must say that, not die with Psych's backtrace.
      return [nil, [error(t('site_yml_unreadable', message: e.message), t('site_yml_unreadable_fix'))]]
    end

    return [nil, [error(t('site_yml_empty'), t('site_yml_missing_fix'))]] unless data.is_a?(Hash)

    [data, [ok(t('site_yml_ok'))]]
  end

  # The language files beside site.yml parse. One that does not stops the
  # build of every language, and the build's message sends the reader
  # here -- which used to say nothing about it. Whether the keys inside are
  # right is `check`'s question, and the build's; this is only whether the
  # file can be read at all.
  # Where the fault is, as near as it can be said. A quote left open is
  # found by reading the file, since Psych names the wrong line for it.
  def yaml_syntax_fix(error, path)
    open_quote = YamlCompat.open_quote_line(File.read(path, encoding: 'utf-8'))
    return t('site_yml_open_quote_fix', line: open_quote) if open_quote

    t('site_yml_syntax_fix', line: error.line, column: error.column)
  rescue SystemCallError
    t('site_yml_syntax_fix', line: error.line, column: error.column)
  end

  #
  # Two more things about them, both from the second new-user trial
  # (25. 9. 2026): a file left behind for a language taken out of
  # site.locales stops the build of every language, and doctor -- where
  # the build's message sends you -- did not name it; and a file copied
  # from the example and never rewritten put the example's German on the
  # Czech pages, with nobody saying so.
  def check_language_yml(root, data)
    files = PathGlob.under(root, 'config', 'site.*.yml').sort
    parsed = {}
    findings = files.filter_map do |path|
      parsed[path] = YAML.load_file(path)
      nil
    rescue Psych::SyntaxError => e
      error(t('language_yml_syntax', file: File.basename(path), message: e.problem.to_s),
            yaml_syntax_fix(e, path))
    rescue StandardError
      nil
    end
    stray = stray_language_files(files, data)
    # A stray file is not read at all, so what text it holds shows nowhere:
    # "nothing reads it" beside "its pages show it" said both (fleet, 26. 9.).
    published = parsed.reject { |path, _| stray.any? { |finding| finding.text.include?("config/#{File.basename(path)}") } }
    findings + stray + template_language_texts(root, published) + build_stoppers(root)
  end

  # What the build of EVERY language stops on, in the words `check` has
  # for it. Doctor is where the build's message sends somebody and where
  # the installer sends them after an edit by hand ("reports every problem
  # in it at once"), and it answered "0 problems" to a language with no
  # locale file, a key the engine does not read, a translation of a widget
  # the site does not have, a menu that goes elsewhere, an empty tag label
  # and the table site.yml kept before 1.9 -- with the site unable to
  # build in any language (fleet, 8. 10. 2026). A stray file and a file
  # that does not parse are named above already, in doctor's own words.
  def build_stoppers(root)
    found = Checker.check_unknown_locales(root) + Checker.check_language_key_moved(root) + Checker.check_language_files(root)
    found.select(&:error?).reject { |finding| %i[language_file_stray language_file_syntax].include?(finding.kind) }
         .map { |finding| error(finding.text, finding.fix) }
  rescue StandardError
    []
  end

  # The build's own rule: a file for every published language but the
  # site's own, which config/site.yml speaks.
  def stray_language_files(files, data)
    own = dig(data, 'site', 'lang').to_s
    own = 'en' if own.empty?
    published = Array(dig(data, 'site', 'locales')).map(&:to_s) - [own]
    files.filter_map do |path|
      code = File.basename(path)[/\Asite\.(.+)\.yml\z/, 1]
      next if published.include?(code)
      # The site's own language is published; its file is config/site.yml.
      if code == own
        next error(I18n.t('check.language_file_own', file: "config/#{File.basename(path)}"), I18n.t('check.language_file_own_fix'))
      end

      error(I18n.t('check.language_file_stray', file: "config/#{File.basename(path)}"), I18n.t('check.language_file_stray_fix'))
    end
  end

  def template_language_texts(root, parsed)
    example = begin
      YAML.load_file(File.join(root, 'config', 'site.lang.yml.example'))
    rescue StandardError
      nil
    end
    return [] unless example.is_a?(Hash)

    parsed.filter_map do |path, lang_data|
      next unless lang_data.is_a?(Hash)

      stale = LanguageFile::TEXTS.flat_map do |section, keys|
        keys.select { |key| !dig(example, section, key).nil? && dig(lang_data, section, key) == dig(example, section, key) }
            .map { |key| "#{section}.#{key}" }
      end
      next if stale.empty?

      warn(t('language_yml_template', file: File.basename(path), keys: stale.join(', ')), t('language_yml_template_fix'))
    end
  end

  # --- identity ------------------------------------------------------

  # What the site cannot render without. Deliberately NOT the whole chrome:
  # the templates guard everything whose emptiness is a legitimate answer,
  # and a check that calls a supported state an error is worse than no check
  # -- it teaches its reader to ignore the red.
  #
  # about.html and footer.copyright used to sit here and were exactly that:
  # templates/partials/footer.html.erb drops the copyright line when the
  # value is empty and aside.html.erb does the same with the about card, yet
  # a site that had chosen either was answered with "footer.copyright is
  # missing from config/site.yml" and exit 1. Neither goes unwatched: both
  # are still flagged by check_placeholders -- the copyright through the
  # PLACEHOLDERS hash, about.html through the substring check beside it --
  # so an install that merely has not filled them in yet is still told,
  # as something worth a look rather than as a fault.
  REQUIRED = [
    %w[site title], %w[site short_name], %w[site description], %w[site author],
    %w[banner src]
  ].freeze

  def check_identity(data)
    # .to_s.strip: a key present but EMPTY ('title: ""') builds an empty
    # <title> on every page -- "present" is not "filled in".
    missing = REQUIRED.reject { |path| !dig(data, *path).to_s.strip.empty? }
    findings = missing.map { |path| error(t('key_missing', key: path.join('.'))) }

    base = ENV['SITE_BASE_URL'].to_s.empty? ? dig(data, 'site', 'base_url').to_s : ENV['SITE_BASE_URL'].to_s
    if base.empty?
      findings << error(t('base_url_missing'), t('base_url_missing_fix'))
    elsif base == 'https://example.com'
      findings << warn(t('base_url_placeholder'), t('base_url_placeholder_fix'))
    elsif !(parts = base.match(%r{\Ahttps?://[^/?#\s]+(?<path>/[^?#\s]*)?(?<rest>[?#]\S*)?\z}))
      # A space anywhere is a shape error too: `https://x.cz/ ` was said to
      # have the path "/ " (second fleet over 1.12, 03/3).
      findings << error(t('base_url_shape', value: base), t('base_url_shape_fix'))
    elsif parts[:rest]
      # Every address is the base_url with a path appended: after a query or
      # a fragment, that path is part of the query (`https://x.cz?lang=cs/feed.xml`).
      findings << warn(t('base_url_query', value: base), t('base_url_path_fix'))
    elsif !(path = parts[:path].to_s.sub(%r{/+\z}, '')).empty?
      # `/blog//` is a path too, not only a trailing slash.
      # A site under a path (https://example.com/blog) is not one this engine
      # builds: its pages ask for /assets/..., the search and the feeds from
      # the root of the domain, so they come out unstyled, or styled by
      # whatever lives at the root -- and nothing said so (the shape check
      # above only looks at the start).
      findings << warn(t('base_url_path', value: base, path: path), t('base_url_path_fix'))
    elsif base.end_with?('/')
      findings << warn(t('base_url_slash', value: base), t('base_url_slash_fix'))
    end

    size = dig(data, 'site', 'page_size')
    findings << error(t('page_size', value: size.inspect)) if size && !(size.is_a?(Integer) && size.positive?)

    # site.locale is a SECOND language switch, independent of site.lang,
    # and only ./setup.sh ever kept the two in step. A site localized by
    # hand -- or one whose language was changed in the file afterwards --
    # announces og:locale on every page to everything that reads one, and
    # nothing anywhere said so. A warning, not an error: en_GB under lang
    # en is a deliberate and correct thing to write.
    locale = dig(data, 'site', 'locale').to_s
    lang = dig(data, 'site', 'lang').to_s
    if !locale.empty? && !lang.empty? &&
       locale.split(/[_-]/).first.to_s.downcase != lang.downcase
      findings << warn(t('locale_mismatch', locale: locale, lang: lang), t('locale_mismatch_fix'))
    end

    # Not "filled in" while any of it is still the example's own text: the
    # placeholder warning names those keys a line above, and a tick right
    # under it said the opposite (newcomer trial, 25. 9. 2026).
    example = REQUIRED.any? { |path| PLACEHOLDERS.key?(path) && dig(data, *path) == PLACEHOLDERS[path] }
    findings << ok(t('identity_ok')) if findings.empty? && !example
    findings
  end

  def check_placeholders(data)
    stale = PLACEHOLDERS.select { |path, value| dig(data, *path) == value }.keys
    stale << %w[about html] if dig(data, 'about', 'html').to_s.include?('A short bio about yourself')
    # Substring, like about.html: the note is folded YAML, so the loaded
    # value differs from the template file's literal text by its wrapping.
    stale << %w[footer note_html] if dig(data, 'footer', 'note_html').to_s.include?('caught your eye')

    social = data['social']
    stale << %w[social] if social.is_a?(Array) && social.any? { |s| s.is_a?(Hash) && s['url'].to_s.include?('yourname') }

    links = dig(data, 'footer', 'links')
    stale << %w[footer links] if links.is_a?(Array) && links.any? { |l| l.is_a?(Hash) && l['url'] == 'https://example.com' }

    return [] if stale.empty?

    [warn(t('placeholders', keys: stale.map { |k| k.join('.') }.join(', ')), t('placeholders_fix'))]
  end

  def check_locale(data)
    lang = dig(data, 'site', 'lang') || 'en'
    path = File.join(ROOT, 'locales', "#{lang}.yml")
    return [] if File.exist?(path)

    available = PathGlob.under(ROOT, 'locales', '*.yml').map { |f| File.basename(f, '.yml') }.sort
    [error(t('lang_unknown', lang: lang), t('lang_unknown_fix', available: available.join(', ')))]
  end

  # A typo here is invisible until months later: Ruby silently falls back
  # to UTC for an unknown zone, so "Europe/Praha" timestamps and publishes
  # everything two hours off and nothing ever says so. SiteConfig aborts
  # on it; doctor is the place that finds it before the abort does.
  def check_timezone(data)
    zone = dig(data, 'site', 'timezone').to_s.strip
    return [] if zone.empty?

    valid = zone.match?(SiteConfig::ZONE_NAME_RE) &&
            (zone == 'UTC' || File.exist?(File.join('/usr/share/zoneinfo', zone)))
    return [ok(t('timezone_ok', zone: zone))] if valid

    [error(t('timezone_unknown', zone: zone), t('timezone_unknown_fix'))]
  end

  # --- network -------------------------------------------------------

  # The value of comments.approval, read the way SiteConfig reads it, so
  # the two cannot drift apart into disagreeing about the same file.
  def approval_value(data)
    dig(data, 'comments', 'approval').to_s.strip.downcase
  end

  # Is moderation actually switched on? Only the modes the engine accepts
  # count: a value it will refuse is a config that publishes nothing at
  # all, not one that moderates.
  def moderated?(data)
    %w[fav favourite favorite].include?(approval_value(data))
  end

  # Did the author MEAN to moderate? Anything other than absent/off, even
  # a value the engine refuses. Used where a green line would contradict
  # a finding check_comments is about to make.
  def moderation_wanted?(data)
    value = approval_value(data)
    !(value.empty? || value == 'off' || value == 'false')
  end

  def check_network(data)
    mastodon = dig(data, 'mastodon', 'instance')
    bluesky = dig(data, 'bluesky', 'handle')
    # Whether the credentials that network needs are actually in env.sh.
    # Under moderation this is not "announcements are on hold": without
    # them PostStats cannot ask which replies were favourited, so no
    # comment can ever be published -- which is why check_comments has to
    # be told, and why the missing-credential line below is an error
    # rather than advice when moderation is on.
    credentials = if mastodon
                    !ENV['MASTODON_ACCESS_TOKEN'].to_s.empty?
                  elsif bluesky
                    !ENV['BLUESKY_APP_PASSWORD'].to_s.empty?
                  else
                    false
                  end
    moderated = moderated?(data)

    findings = []
    if mastodon && bluesky
      # Two networks used to return early, which meant the one command
      # whose whole purpose is to report everything at once reported this
      # and stopped -- a broken comments.approval underneath waited for a
      # second run. The per-network credential lines stay out of the way
      # here (nobody can say which of the two they belong to while the
      # config names both), but check_comments below runs either way.
      findings << error(t('both_networks'), t('both_networks_fix'))
    elsif mastodon
      findings << error(t('mastodon_instance_shape', value: mastodon)) if mastodon.to_s.include?('/')
      if ENV['MASTODON_ACCESS_TOKEN'].to_s.empty?
        findings << if moderated
                      error(t('mastodon_token_missing'), t('mastodon_token_missing_fix'))
                    else
                      warn(t('mastodon_token_missing'), t('mastodon_token_missing_fix'))
                    end
      else
        findings << ok(t('mastodon_ok', instance: mastodon))
      end
      length = dig(data, 'mastodon', 'toot_length')
      findings << error(t('toot_length', value: length.inspect)) if length && !(length.is_a?(Integer) && length.positive?)
      # Same guard as its sibling, because the same kind of mistake is
      # silent in the same way: this number is subtracted from the budget
      # every announcement is composed against, so a string or a negative
      # there cuts every perex short (or lets a toot overflow) with
      # nothing on screen to say why.
      reserved = dig(data, 'mastodon', 'link_length')
      if reserved && !(reserved.is_a?(Integer) && !reserved.negative?)
        findings << error(t('link_length', value: reserved.inspect))
      end
    elsif bluesky
      if ENV['BLUESKY_APP_PASSWORD'].to_s.empty?
        findings << if moderated
                      error(t('bluesky_password_missing'), t('bluesky_password_missing_fix'))
                    else
                      warn(t('bluesky_password_missing'), t('bluesky_password_missing_fix'))
                    end
      else
        findings << ok(t('bluesky_ok', handle: bluesky))
      end
    # "No comments network configured" is a fine thing to say about a site
    # that wanted none. On a site asking for moderation it is a tick
    # printed next to the error saying moderation has nothing to moderate
    # -- and sorted by severity the two land twenty lines apart, so the
    # reader gets the diagnosis and then a green line denying it.
    elsif !moderation_wanted?(data)
      # "No network configured" is the truth about a site that wanted none,
      # and a lie about a site whose owner filled in an instance and a token
      # under a header they left commented out: the section is absent, so
      # every check here agrees the site is fine, and the tick confirms the
      # one belief that is wrong. A credential in env.sh is the evidence
      # that somebody meant to have a network -- nobody issues an access
      # token for a site that announces nothing -- so with one of those in
      # hand, silence stops being an answer.
      stranded = { 'MASTODON_ACCESS_TOKEN' => 'mastodon:', 'BLUESKY_APP_PASSWORD' => 'bluesky:' }
                 .reject { |var, _| ENV[var].to_s.empty? }
      findings << if stranded.empty?
                    ok(t('no_network'))
                  else
                    warn(t('credentials_no_network', vars: stranded.keys.join(', ')),
                         t('credentials_no_network_fix', sections: stranded.values.join(' / ')))
                  end
    end
    findings.concat(check_comments(data, mastodon || bluesky, credentials: credentials))
    findings.concat(check_reply_from_own_server(data))
    findings
  end

  # Moderation has three ways to be configured into silence, and all three
  # end the same way -- a site whose comments simply stop appearing, with
  # nothing on the page to say why. Each gets named here instead.
  #
  # credentials defaults to true so a caller that only has the config in
  # hand still gets every finding the config alone can support.
  def check_comments(data, network, credentials: true)
    approval = approval_value(data)

    # A comments: section that exists and holds nothing moderation reads.
    # `approval` is the only key anything in this engine looks for under
    # it, so anything else there is a misspelling of it -- and a misspelled
    # key does not fail: it reads as absent, moderation quietly does not
    # happen, and every reply is published. That is the one wrong answer
    # this whole feature exists to prevent, arrived at by a typo, and until
    # now doctor handed such a site a clean bill of health. Reported before
    # the empty check below, which would otherwise swallow it.
    if approval.empty?
      section = dig(data, 'comments')
      # `reply_from_own_server` is the other key this engine reads here; a
      # section holding only that one is not a misspelled `approval`.
      unknown = section.is_a?(Hash) ? section.keys.map(&:to_s) - %w[reply_from_own_server] : []
      if unknown.any?
        return [error(t('approval_key_unknown', keys: unknown.join(', ')),
                      t('approval_key_unknown_fix'))]
      end
    end

    return [] if approval.empty? || approval == 'off' || approval == 'false'

    # `approval: on` reaches here as "true" -- YAML, not the author. The
    # value in a plain "unknown value X" message would be one they never
    # typed, so that case gets named for what it is.
    return [error(t('approval_boolean'), t('approval_boolean_fix'))] if approval == 'true'

    unless %w[fav favourite favorite].include?(approval)
      # .inspect, not the bare value: "fav" copied out of a web page
      # arrives with a non-breaking space on the end, and interpolated
      # raw it was reported as an unknown `fav` -- a message naming as
      # wrong something that looks exactly right. The quotes are what
      # makes the invisible character visible, so SiteConfig's phrasing
      # of the same complaint wins here too.
      return [error(t('approval_unknown', value: approval.inspect), t('approval_unknown_fix'))]
    end

    # Nothing announces the posts, so no thread exists to approve out of.
    return [error(t('approval_no_network'), t('approval_no_network_fix'))] unless network

    findings = []
    # Only claim the comments are moderated when they can be. With the
    # token empty nothing is ever fetched, comments.json stays empty and
    # the site shows no comments at all -- reported above as the error it
    # is, so the one sentence that must not appear beside it is the green
    # "comments are moderated".
    findings << ok(t('approval_ok')) if credentials
    # The comments now arrive by cron. Without it the site keeps whatever
    # comments.json it last uploaded, forever -- but said unconditionally
    # it was a standing yellow line no site could ever clear, on the sites
    # running the cron exactly as documented as much as on the ones that
    # never set it up. So it is asked the way check_scheduler asks its own
    # question: by looking for evidence the thing has run.
    findings << warn(t('approval_needs_cron'), t('approval_needs_cron_fix')) unless sidebar_ran_recently?
    findings
  end

  # comments.reply_from_own_server says whether the reply link of a Mastodon
  # post is joined by one to the READER'S own server. SiteConfig reads it the
  # way a person writes it -- true or false, on or off, yes or no, which YAML
  # turns into true and false before it gets here -- and refuses anything
  # else, naming the key: the build stops. Said here too, before it does,
  # for the same reason every other key doctor knows is: the sentence that
  # explains it should not be a build that will not run.
  def check_reply_from_own_server(data)
    value = dig(data, 'comments', 'reply_from_own_server')
    return [] if value.nil? || value == true || value == false

    text = value.to_s.strip.downcase
    return [] if text.empty? || %w[true on yes false off no].include?(text)

    # .inspect, for the reason approval's message has it: an invisible
    # character at the end of a value is only visible between quotes.
    [error(t('reply_own_unknown', value: text.inspect), t('reply_own_unknown_fix'))]
  end

  # How long the sidebar refresh may be silent before its absence is worth
  # mentioning. The documented cron is every half hour; a whole day is
  # comfortably longer than any sane schedule and still short enough that
  # a stopped cron is caught while an approved comment is still news.
  SIDEBAR_STALE_AFTER = 24 * 3600

  # scripts/refresh-sidebar.sh leaves no heartbeat of its own, but while
  # moderation is on it rewrites public.nosync/comments.json on every
  # single run (scripts/refresh_sidebar.rb) -- so that file's mtime is the
  # heartbeat, and .stats_full_refresh_at backs it up for the runs that do
  # the weekly full pass. Absent or stale, the site really is not getting
  # its approved comments and the warning is earned.
  def sidebar_ran_recently?
    stamps = [File.join(ROOT, 'public.nosync', 'comments.json'),
              File.join(ROOT, '.stats_full_refresh_at'),
              SIDEBAR_HEARTBEAT].filter_map do |path|
      File.mtime(path) if File.exist?(path)
    rescue SystemCallError
      nil
    end
    return false if stamps.empty?

    (Time.now - stamps.max) <= SIDEBAR_STALE_AFTER
  end

  # What scripts/refresh-sidebar.sh leaves on every run since 1.10: the
  # moment it ran. Before that the only evidence was a side effect of
  # moderated comments (above), which a site without them does not have.
  SIDEBAR_HEARTBEAT = File.join(ROOT, '.last-sidebar-run')

  def sidebar_last_run
    return nil unless File.exist?(SIDEBAR_HEARTBEAT)

    Time.parse(File.read(SIDEBAR_HEARTBEAT).strip)
  rescue StandardError
    begin
      File.mtime(SIDEBAR_HEARTBEAT)
    rescue StandardError
      nil
    end
  end

  # The card of this day is the one widget that needs the cron to be
  # TRUE rather than fresh: its file is for one date, and only
  # refresh-sidebar turns the day over. Switched on without it, the card
  # is there on the day of a build and gone -- heading and all -- the day
  # after, while this report counted it among the cards and said nothing
  # (fleet trial, 8. 10. 2026). Asked like check_scheduler asks: is there
  # evidence the thing runs.
  def check_on_this_day(data)
    return [] unless SiteConfig::Chrome.map(data, 'layout').fetch('sidebar', true)
    return [] unless SiteConfig::Chrome.widgets(data).key?('on_this_day')

    last = sidebar_last_run
    return [] if last && (Time.now - last) <= SIDEBAR_STALE_AFTER
    # An installation whose cron ran before it left a heartbeat: the next
    # run leaves one, and until then the older evidence stands.
    return [] if last.nil? && sidebar_ran_recently?

    note = last ? t('on_this_day_stale', ago: humanize_age(Time.now - last)) : t('on_this_day_never')
    [warn(note, t('on_this_day_fix'))]
  end

  # --- appearance ----------------------------------------------------

  # The declared width/height reserve space before the image loads, so
  # getting them wrong is a layout jump on every page -- and they are
  # copied by hand from whatever the file used to be, which is exactly the
  # kind of thing that goes stale the first time the banner is redrawn.
  def same_ratio?(one, other)
    return false if one.any? { |v| v <= 0 } || other.any? { |v| v <= 0 }

    ((one[0] / one[1]) - (other[0] / other[1])).abs <= (one[0] / one[1]) * 0.005
  end

  def check_banner(data, root)
    src = dig(data, 'banner', 'src').to_s
    return [] if src.empty?

    path = File.join(root, src.sub(%r{\A/}, ''))
    unless File.exist?(path)
      seed = File.join(root, 'assets', 'images', 'defaults', File.basename(path))
      return [ok(t('banner_default'))] if File.exist?(seed)

      return [error(t('banner_missing', path: src), t('banner_missing_fix'))]
    end

    declared = [dig(data, 'banner', 'width'), dig(data, 'banner', 'height')]
    actual = begin
      MediaDimensions.image(path)
    rescue StandardError
      nil
    end
    return [ok(t('banner_ok'))] if actual.nil? || declared.any?(&:nil?)
    return [ok(t('banner_ok'))] if declared.map(&:to_i) == actual.map(&:to_i)
    # What reserves the space is the RATIO: the page scales the banner to
    # its column, and width/height only tell the browser how tall that
    # will be. The default header is declared 940x300 and drawn 1880x600
    # for sharp screens -- nothing moves, and the warning said it would
    # (second trial, 25. 9. 2026).
    return [ok(t('banner_ok'))] if same_ratio?(declared.map(&:to_f), actual.map(&:to_f))

    [warn(t('banner_dimensions', declared: declared.join('x'), actual: actual.join('x')),
          t('banner_dimensions_fix', width: actual[0], height: actual[1]))]
  end

  def check_colors(data)
    colors = data['colors']
    return [] unless colors.is_a?(Hash)

    findings = []
    %w[light dark].each do |mode|
      set = colors[mode]
      next unless set.is_a?(Hash)

      missing = COLOR_KEYS.reject { |k| set.key?(k) }
      findings << warn(t('colors_missing', mode: mode, keys: missing.join(', ')), t('colors_missing_fix')) if missing.any?
      set.each do |key, value|
        next if value.to_s.match?(HEX)

        findings << error(t('colors_hex', mode: mode, key: key, value: value.inspect), t('colors_hex_fix'))
      end
    end
    findings << ok(t('colors_ok')) if findings.empty?
    findings
  end

  # A font file named here but absent from assets/fonts/ renders the site
  # in the fallback, which looks exactly like the config not working. The
  # build already says so; doctor says it without needing a build.
  def check_fonts(data, root)
    faces = dig(data, 'fonts', 'faces')
    return [] unless faces.is_a?(Array)

    missing = faces.filter_map do |face|
      next unless face.is_a?(Hash)

      file = File.basename(face['file'].to_s)
      file unless file.empty? || File.exist?(File.join(root, 'assets', 'fonts', file))
    end
    return [ok(t('fonts_ok'))] if missing.empty?

    [error(t('fonts_missing', files: missing.join(', ')), t('fonts_missing_fix'))]
  end

  # Both ways site.extra_css can fail are silent ones: style-src is 'self',
  # so a stylesheet from another origin is dropped by the browser without a
  # word, and a local path with a typo in it 404s just as quietly. Either
  # way the page loads and merely looks undressed, which reads as "the
  # skin doesn't work" rather than "this line is wrong".
  def check_extra_css(data, root)
    entries = dig(data, 'site', 'extra_css')
    entries = [entries] if entries.is_a?(String)
    return [] unless entries.is_a?(Array) && entries.any?

    findings = []
    entries.each do |raw|
      href = raw.to_s.strip
      next if href.empty?

      if !href.start_with?('/') || href.start_with?('//')
        findings << error(t('extra_css_remote', value: href), t('extra_css_remote_fix'))
        next
      end

      # Only /assets/ can be checked against the tree -- anything else is
      # generated by the build or dropped in by hand, and a missing-file
      # claim about it would be a guess.
      next unless href.start_with?('/assets/')

      path = File.join(root, href.sub(%r{\A/}, ''))
      findings << error(t('extra_css_missing', value: href), t('extra_css_missing_fix')) unless File.exist?(path)
    end
    findings << ok(t('extra_css_ok', count: entries.size)) if findings.empty?
    findings
  end

  # A menu item pointing at nothing is as quiet as any other config
  # mistake: the build renders the link, the deploy ships it, and the
  # reader finds the 404. It happens most easily to the entries that were
  # RIGHT once -- a post that got renamed, a tag whose last post was
  # unpublished, a page deleted after the menu was written.
  #
  # Only for a site that has a `nav:` list at all, and the archive is read
  # only then: a site using the derived menu pays nothing for this.
  #
  # The set of addresses is Checker's, not a second copy of it. A doctor
  # that disagreed with check about what the build produces would be worse
  # than one that said nothing -- and this is exactly the kind of list
  # (tags, posts, pages, redirect stubs) that drifts if it is written
  # twice. An `url:` off the site is left alone: pointing at somebody
  # else's page is a legitimate menu item, and whether it answers is
  # `check --online`'s question, not this one.
  def check_nav(data, root)
    entries = data['nav']
    return [] unless entries.is_a?(Array) && entries.any?

    posts = Checker.load_posts(root)
    known = Checker.known_paths(posts, root: root)
    # Asked of Checker, because the build only writes a tag page for a tag
    # some post in the STREAM carries: counting a draft's tag as known let
    # doctor tick a menu whose items 404 on every page of the site.
    tags = Checker.stream_tags(posts)

    findings = []
    entries.each_with_index do |entry, at|
      next unless entry.is_a?(Hash)

      label = entry['label'].to_s.strip
      # A group is a label over the items after it, and leads nowhere: an
      # address written on one is never followed, and a group with no item
      # under it is left out of the menu altogether. Neither stops a build,
      # and either way the menu is not the one its author wrote.
      if SiteConfig::Chrome.nav_group?(entry)
        target = %w[tag series url].map { |key| entry[key].to_s.strip }.find { |value| !value.empty? }
        findings << error(t('nav_group_address', label: label, target: target), t('nav_group_address_fix')) if target
        held = entries[(at + 1)..].take_while { |e| !SiteConfig::Chrome.nav_group?(e) }
        if !label.empty? && held.none? { |e| SiteConfig::Chrome.nav_item?(e) }
          findings << warn(t('nav_group_empty', label: label), t('nav_group_empty_fix'))
        end
        next
      end
      slug = entry['tag'].to_s.strip
      if !slug.empty?
        # Compared through Slug.slugify, because that is what the build
        # names a tag page with. A menu written with the tag's DISPLAY
        # name -- `tag: "Foto Praha"` for a page built at
        # /tag/foto-praha/ -- was told no post carried it and sent its
        # owner looking for a post that had been retagged; the posts were
        # there all along and the entry was simply in the wrong form.
        # Still an error either way: the build addresses the tag exactly
        # as written, so the item does 404 from every page.
        unless tags.include?(slug) || posts.empty?
          folded = Slug.slugify(slug)
          findings << if tags.include?(folded)
                        error(t('nav_tag_display_form', label: label, tag: slug, slug: folded),
                              t('nav_tag_display_form_fix', slug: folded))
                      else
                        error(t('nav_tag_missing', label: label, tag: slug), t('nav_tag_missing_fix'))
                      end
        end
        next
      end

      # A series item leads to the series' listing, which the build writes
      # only for a series with two published parts and a name short enough
      # to be a directory -- the same answer check gives (known_paths).
      series = entry['series'].to_s.strip
      unless series.empty?
        path = "/series/#{Slug.slugify(series)}/"
        unless known.include?(path) || posts.empty?
          findings << error(t('nav_series_missing', label: label, series: series), t('nav_series_missing_fix'))
        end
        next
      end

      url = entry['url'].to_s.strip
      next if url.empty?

      # `about` rather than `/about/`. The browser reads it against the
      # page the menu is standing on, so the item points somewhere
      # different from every page -- and from the front page it may even
      # work, which is exactly why it survives being looked at.
      if relative_nav_url?(url)
        fixed = "/#{url.delete_prefix('/')}/"
        findings << error(t('nav_url_relative', label: label, url: url), t('nav_url_relative_fix', url: fixed))
        next
      end

      next unless url.start_with?('/')
      next if url.start_with?('//', '/type/')
      # /assets/ is not automatically sound: it is a real file on disk, and
      # a menu item naming one that is not there 404s on every page of the
      # site while doctor called the menu fine.
      if url.start_with?('/assets/')
        next if nav_asset_present?(root, url)

        findings << error(t('nav_url_missing', label: label, url: url), t('nav_asset_missing_fix'))
        next
      end
      # Nothing to judge against on an archive with no posts in it yet.
      next if posts.empty?
      # A menu address is a URL, not a path: `/o-mne/#kontakt` is an anchor
      # on a page that exists and `/search/?q=foto` is a query the search
      # page reads. Judged raw, both were reported as addresses the site
      # does not answer at, the install failed, and the fix text sent the
      # owner looking for a post that had been "renamed or deleted" -- a
      # post that was never renamed. check has split these off before
      # comparing since it was written; the /assets/ branch above does it
      # too. This is the one place that did not.
      path = url.split('#').first.to_s.split('?').first.to_s
      # A bare "#kontakt" or "?q=x" is a same-page address: there is
      # nothing left to look up and nothing wrong with it.
      next if path.empty?
      next if known.include?(path) || known.include?("#{path}/")

      findings << error(t('nav_url_missing', label: label, url: url), t('nav_url_missing_fix'))
    end
    items = entries.count { |e| SiteConfig::Chrome.nav_item?(e) && !SiteConfig::Chrome.nav_group?(e) }
    findings << ok(t('nav_ok', count: items)) if findings.empty? && !posts.empty?
    findings
  end

  # A menu item's address is a URL, and the raw string is not a path: a
  # #fragment, a ?query and percent escapes all belong in one and none of
  # them belong on disk. And the file the address serves may be one the
  # BUILD generates (colors.css; the banner seeded out of defaults/), so
  # what the site actually answers -- public.nosync -- counts as present
  # too. Judged raw, doctor flagged five working menu items on one config
  # and failed the install for them.
  def nav_asset_present?(root, url)
    path = url.split('#').first.to_s.split('?').first.to_s.delete_prefix('/')
    return false if path.empty?

    [path, Checker.percent_decoded(path)].uniq.any? do |form|
      File.exist?(File.join(root, form)) || File.exist?(File.join(root, 'public.nosync', form))
    end
  end

  # An address that is neither on this site nor anywhere else -- it only
  # means something relative to wherever it is written, which for a menu
  # is every page at a different depth.
  def relative_nav_url?(url)
    return false if url.start_with?('/', '#')
    return false if url.include?('://')

    !url.start_with?('mailto:', 'tel:')
  end

  # Where the toots widget would ask, given the config as written -- the
  # same fallback the fetcher uses (lib/mastodon_fetcher.rb), so doctor and
  # the fetcher cannot disagree about whether a site has an instance.
  def instance_for_toots(data, conf)
    (conf['instance'] || dig(data, 'mastodon', 'instance')).to_s.strip
  end

  # And who the Bluesky card would ask about. The fetcher takes
  # widgets.bluesky.handle and falls back to bluesky.handle, because a site
  # that announces to Bluesky has already said its handle once -- so a
  # flat WIDGET_REQUIRED entry would have cried wolf on every site that
  # fills it in the second way. Without either, the card is drawn on every
  # page, never fetched and never filled, and doctor said the widgets were
  # all in order.
  def handle_for_bluesky(data, conf)
    (conf['handle'] || dig(data, 'bluesky', 'handle')).to_s.strip
  end

  # Each widget needs the one value that identifies what it should show.
  # Without it the refresh writes an empty file and the sidebar silently
  # shows nothing -- a failure with no symptom anywhere else.
  WIDGET_REQUIRED = {
    'toots' => 'account_id',
    'pixelfed' => 'feed_url',
    'commits' => 'username',
    'rss' => 'feed_url'
  }.freeze

  # Everything the config says that the engine cannot use -- read from
  # SiteConfig::Chrome, the same function the build warns from, so the two
  # cannot name a different set of keys. Before this, doctor knew about
  # three list keys and nothing else: a widget name with a typo in it took
  # the sidebar off every page of the site while this said the config was
  # healthy, and an `about:` written as a list ended the build in a
  # TypeError out of an ERB template.
  COMPLAINT_TEXT = {
    not_a_list: %w[list_shape list_shape_fix],
    not_a_map: %w[map_shape map_shape_fix],
    unknown_widget: %w[widget_unknown widget_unknown_fix],
    widget_shape: %w[widget_shape widget_shape_fix],
    nav_item: %w[nav_item_shape nav_item_shape_fix],
    not_text: %w[text_shape text_shape_fix]
  }.freeze

  def check_chrome_shapes(data)
    SiteConfig::Chrome.complaints(data).map do |kind, what|
      text_key, fix_key = COMPLAINT_TEXT.fetch(kind, %w[list_shape list_shape_fix])
      error(t(text_key, key: what, name: what, index: what), t(fix_key))
    end
  end

  # A column reserved on every page with nothing to put in it. Since 1.4 the
  # build stops drawing it, so this is the sentence that says why the site
  # changed shape after an upgrade -- and names the switch that says it on
  # purpose.
  def check_sidebar(data)
    return [] unless SiteConfig::Chrome.map(data, 'layout').fetch('sidebar', true)

    cards = SiteConfig::Chrome.widgets(data).size
    cards += 1 unless SiteConfig::Chrome.map(data, 'about')['html'].to_s.strip.empty?
    return [warn(t('sidebar_empty'), t('sidebar_empty_fix'))] if cards.zero?

    [ok(t('sidebar_ok', count: cards))]
  end

  def check_widgets(data)
    widgets = data['widgets']
    return [] unless widgets.is_a?(Hash)

    findings = []
    widgets.each do |name, conf|
      # Both of these are named by check_chrome_shapes, from the same list
      # the build warns from; naming them twice would only make the report
      # longer, not truer.
      next unless conf.is_a?(Hash) && SiteConfig::Chrome::CARDS.include?(name)

      required = WIDGET_REQUIRED[name]
      if required && conf[required].to_s.empty?
        findings << error(t('widget_incomplete', name: name, key: required))
      elsif name == 'toots' && !AccountId.plausible?(conf['account_id'])
        # The id, not the @handle -- the single most common way this
        # widget is filled in wrong, and it fails silently. What counts
        # as an id (Mastodon numbers, GoToSocial ULIDs, Pleroma flakes)
        # lives in lib/account_id.rb, shared with the style wizard.
        findings << error(t('widget_account_id', value: conf['account_id'].inspect), t('widget_account_id_fix'))
      end

      # Asked separately rather than as another branch above: WHO and WHERE
      # are two different mistakes and a config can make both at once. As an
      # elsif this hid the @handle error behind the missing instance, which
      # is a report that fixes one thing and then surprises you with the
      # next -- and the reason a test caught it here is that it had one.
      if name == 'bluesky' && handle_for_bluesky(data, conf).empty?
        findings << error(t('widget_incomplete', name: name, key: 'handle'))
      end

      if name == 'toots' && instance_for_toots(data, conf).empty?
        # The account id alone does not say WHERE to ask. The fetcher takes
        # widgets.toots.instance and falls back to mastodon.instance, so a
        # site with neither has a widget that can never fill itself -- and
        # the only symptom is an empty card, which looks exactly like an
        # author who has not posted lately.
        findings << error(t('widget_toots_instance'), t('widget_toots_instance_fix'))
      end

      # The commits widget's own two settings, checked by the same rules the
      # fetcher uses (lib/forge_address.rb) rather than by a second copy of
      # them. Each mistake here ends as an empty card, and an empty card is
      # indistinguishable from an author who has not pushed lately.
      if name == 'commits'
        if ForgeAddress.username(conf['username']).nil?
          findings << error(t('widget_username', value: conf['username'].inspect), t('widget_username_fix'))
        end
        instance = conf['instance'].to_s.strip
        unless instance.empty?
          if ForgeAddress.base(instance).nil?
            findings << error(t('widget_instance', value: conf['instance'].inspect), t('widget_instance_fix'))
          elsif ForgeAddress.path_under_host?(instance)
            # A forge two directories deep is unusual, not impossible, so
            # this is a look rather than a refusal.
            findings << warn(t('widget_instance_repo', value: conf['instance'].inspect), t('widget_instance_repo_fix'))
          end
        end
      end

      # No word about a missing heading any more: the engine says one itself
      # (chrome.* in locales/), and one written empty is the site deciding it
      # wants none.
      limit = conf['limit']
      findings << error(t('widget_limit', name: name, value: limit.inspect)) if limit && !(limit.is_a?(Integer) && limit.positive?)
    end
    drawable = SiteConfig::Chrome.widgets(data).size
    findings << ok(t('widgets_ok', count: drawable)) if findings.empty? && drawable.positive?
    findings
  end

  def check_publishing(data)
    section = dig(data, 'publishing')
    # A section that is not a map -- a string, a list, `publishing: true`
    # -- holds neither slots nor the key: the engine reads both as unset,
    # and nothing said why (third fleet, 10. 10. 2026).
    return [error(t('publishing_shape', value: section.inspect[0, 60]), t('publishing_shape_fix'))] if !section.nil? && !section.is_a?(Hash)

    publishing_partial(data) + publishing_slots(data)
  end

  # publishing.allow_partial is read as on only when it IS true. A word in
  # quotes ("true", "yes") is a string, the engine goes on asking about
  # every post, and nothing but this line says why. The key written with
  # nothing after it is nil, and is said as "".
  def publishing_partial(data)
    section = dig(data, 'publishing')
    return [] unless section.is_a?(Hash) && section.key?('allow_partial')

    said = section['allow_partial']
    return [] if said == true || said == false

    [error(t('allow_partial_shape', value: said.nil? ? '""' : said.inspect), t('allow_partial_shape_fix'))]
  end

  def publishing_slots(data)
    slots = dig(data, 'publishing', 'slots')
    return [] unless slots

    unless slots.is_a?(Array)
      return [error(t('slots_shape'))]
    end

    bad = slots.reject { |s| s.to_s.match?(/\A(mon|tue|wed|thu|fri|sat|sun|daily)\s+([01]?\d|2[0-3]):[0-5]\d\z/i) }
    return [ok(t('slots_ok', count: slots.size))] if bad.empty?

    [error(t('slots_bad', values: bad.map(&:inspect).join(', ')), t('slots_bad_fix'))]
  end

  # Is anything actually running the queue? A scheduled post that never
  # publishes looks, from inside, exactly like a scheduled post whose time
  # has not come -- so the engine could not tell, and neither could the
  # author: a post sits past its date and nothing anywhere says why. The
  # cron writes a heartbeat on every tick; this reads it.
  #
  # Only ever speaks when there IS a queue. A site that schedules nothing
  # needs no scheduler, and telling it otherwise would be noise on every
  # single run.
  SCHEDULER_STALE_AFTER = 2 * 3600

  # The site owes a deploy: something published and the upload that should
  # have followed did not happen. The marker is written by every path that
  # can leave that debt -- the manual publish and the cron alike -- but the
  # only thing that ever READ it was the scheduled run, which is optional.
  # On an install without that cron the message said "the next scheduled
  # run will retry it" about a run that does not exist, and nothing else
  # mentioned the debt again.
  def check_deploy_pending
    marker = File.join(ROOT, '.deploy-pending')
    return [] unless File.exist?(marker)

    since = begin
      Time.parse(File.read(marker).strip)
    rescue StandardError
      File.mtime(marker)
    end
    [error(t('deploy_pending', ago: humanize_age(Time.now - since)), t('deploy_pending_fix'))]
  end

  # The machine translator (env.sh), when anybody has set one up. Nothing is said
  # of an installation that has not: the feature is optional, and a line on
  # every run about a thing nobody asked for is noise. One that has set
  # something gets told whether it is whole -- before `translate --auto` finds
  # out at the first translation, in the middle of writing. Read by
  # AutoTranslate itself, from the environment this run was given (the wrapper
  # sources env.sh): the settings mean what the translator takes them to mean.
  # The editor `add`, `edit` and the wizard open when nobody has named one.
  # macOS now ships pico under the name nano: it works (the engine starts it
  # with -w, lib/default_editor.rb), but it does not wrap a long line on the
  # screen, so a paragraph runs off to the right -- worth knowing, and one
  # command away from GNU nano. Nothing is said when $EDITOR or $VISUAL is
  # set: that is somebody's own choice.
  # A Ruby that no longer gets security fixes, or a maintained one below
  # its fixed release (see lib/ruby_support.rb). A warning, not an error:
  # the engine runs on it and is not known to be hit; the machine is.
  def check_ruby
    version = RubySupport.current
    case RubySupport.status(version)
    when :end_of_life
      [warn(t('ruby_end_of_life', version: version), t('ruby_end_of_life_fix', fixed: RubySupport.fixed_list))]
    when :unpatched
      [warn(t('ruby_unpatched', version: version), t('ruby_unpatched_fix', fixed: RubySupport.fixed_for(version)))]
    else
      []
    end
  end

  def check_editor
    return [] unless [ENV['EDITOR'], ENV['VISUAL']].all? { |e| e.to_s.strip.empty? }

    require_relative 'default_editor'
    if DefaultEditor.nano_path.nil?
      [warn(t('editor_missing'), t('editor_missing_fix'))]
    elsif DefaultEditor.pico?
      [warn(t('editor_pico', path: DefaultEditor.nano_path), t('editor_pico_fix'))]
    else
      []
    end
  end

  def check_translator
    kind = ENV['TRANSLATOR'].to_s.strip.downcase
    command = ENV['TRANSLATOR_COMMAND'].to_s.strip
    return [] if kind.empty? && command.empty?

    begin
      AutoTranslate.adapter(ENV)
    rescue AutoTranslate::Error => e
      reason = I18n.t("cli.auto_#{e.code}", detail: e.detail).to_s.strip
      return [warn(t('translator_incomplete', reason: reason), t('translator_incomplete_fix'))]
    end

    how = if kind.empty? || kind == 'command'
            Shellwords.split(command).first.to_s
          else
            [kind, ENV['TRANSLATOR_MODEL'].to_s.strip].reject(&:empty?).join(', ')
          end
    # The program, found the way it will be run: by name on PATH, or by its
    # path. A missing one -- `claude` or `ollama` not on the PATH of this
    # shell, or of the one the apps arrive in -- was "set up" until the first
    # translation said otherwise.
    if kind.empty? || kind == 'command'
      program = how
      found = program.include?('/') ? File.file?(program) && File.executable?(program) : find_program(program)
      return [warn(t('translator_program_missing', program: program), t('translator_program_missing_fix'))] unless found
    end
    findings = [ok(t(AutoTranslate.remote_allowed?(ENV) ? 'translator_ok' : 'translator_ok_denied', how: how))]
    # A number the engine cannot read is replaced by its default without a
    # word; said here, where somebody who wanted a longer limit will look.
    { 'TRANSLATOR_TIMEOUT' => AutoTranslate::DEFAULT_SECONDS, 'TRANSLATOR_MAX_TOKENS' => 16_000 }.each do |name, default|
      value = ENV[name].to_s.strip
      next if value.empty? || (value.match?(/\A\d+\z/) && value.to_i.positive?)

      findings << warn(t('translator_number_unread', name: name, value: value.inspect, default: default),
                       t('translator_number_unread_fix', name: name))
    end
    said = ENV['TRANSLATOR_REMOTE'].to_s.strip.downcase
    unless said.empty? || %w[allow on yes true 1 deny off no false 0 never].include?(said)
      findings << warn(t('translator_remote_unknown', value: said.inspect), t('translator_remote_unknown_fix'))
    end
    findings
  end

  # Toots a failed deploy left owed (Publishing::ANNOUNCE_PENDING): a post is
  # announced only once its page is live, so a deploy that did not go
  # through leaves its toot waiting -- for the next scheduled run, which on an
  # install without that cron does not exist. Only what is still owed is
  # said: a line whose post is gone, back in drafts, unlisted or already
  # announced (by hand, with `toot`) is a debt that no longer is one.
  # Read here from the files themselves, not through Publishing (see the note
  # at the top of this file).
  def check_announce_pending(data = {})
    marker = File.join(ROOT, '.announce-pending')
    return [] unless File.exist?(marker)

    # A site that announces nowhere owes no toot, whatever the file says.
    bluesky = !dig(data, 'bluesky', 'handle').to_s.strip.empty?
    return [] unless bluesky || !dig(data, 'mastodon', 'instance').to_s.strip.empty?

    # A line is the path, a tab and when it was owed (the time is the cron's).
    lines = File.readlines(marker, chomp: true, encoding: 'utf-8').map { |line| line.scrub.split("\t", 2).first.to_s.strip }
    # A line whose file is gone: a post renamed or moved by an engine before
    # the debt went along with it (second fleet over 1.12, 02/1), or by
    # hand. The next run settles it without a word, so this is the moment
    # to say which post it was.
    gone = lines.reject(&:empty?).uniq.reject { |rel| File.exist?(File.join(content_dir, rel)) }
    findings = gone.empty? ? [] : [warn(t('announce_pending_gone', count: gone.size, paths: gone.first(5).join(', ')),
                                        t('announce_pending_gone_fix'))]
    owed = lines.reject(&:empty?).uniq.filter_map do |rel|
      post = begin
        JSON.parse(File.read(File.join(content_dir, rel), encoding: 'utf-8'))
      rescue StandardError
        nil
      end
      next unless post.is_a?(Hash) && post['state'] == 'published'
      next if %w[mastodon_url bluesky_url bluesky_uri].any? { |field| !post[field].to_s.strip.empty? }
      next if %w[true yes 1].include?(post['unlisted'].to_s.strip.downcase)

      post['slug'].to_s
    end
    return findings if owed.empty?

    findings + [warn(t('announce_pending', count: owed.size, slugs: owed.first(5).join(', ')),
                     t('announce_pending_fix', command: bluesky && dig(data, 'mastodon', 'instance').to_s.strip.empty? ? 'bluesky' : 'toot'))]
  rescue SystemCallError
    []
  end

  def check_scheduler
    queue = scheduled_posts
    return [] if queue.empty?

    last = scheduler_last_run
    overdue = queue.count { |date| date <= Time.now }

    if last.nil?
      # Nothing has ever run it here. With posts already waiting, that is
      # the difference between a blog that publishes itself and one that
      # does not -- said as an error when something is already late.
      note = t('scheduler_never', count: queue.size)
      return [overdue.positive? ? error(note, t('scheduler_fix')) : warn(note, t('scheduler_fix'))]
    end

    age = Time.now - last
    if age <= SCHEDULER_STALE_AFTER
      # A live runner and a post still sitting past its date is the worst
      # of the three states, and it used to be the only one that read as
      # ✅: something IS running the queue, so the heartbeat is fresh --
      # and the post is not going out, tick after tick, because every
      # attempt fails. "The queue has 1 post waiting and something ran it
      # 0 minutes ago" was true and told nobody anything.
      return [error(t('scheduler_overdue', count: overdue, ago: humanize_age(age)),
                    t('scheduler_overdue_fix'))] if overdue.positive?

      return [ok(t('scheduler_ok', count: queue.size, ago: humanize_age(age)))]
    end

    stale = t('scheduler_stale', ago: humanize_age(age), count: queue.size)
    [overdue.positive? ? error(stale, t('scheduler_fix')) : warn(stale, t('scheduler_fix'))]
  end

  # Dates of everything waiting in the queue, read the way the cron reads
  # it: a scheduled post is a draft carrying the flag, not a state of its
  # own.
  # Same two paths Publishing owns, rebuilt from ROOT rather than required
  # (see the note at the top of this file).
  def content_dir
    File.join(ROOT, 'content.nosync', 'posts')
  end

  def scheduler_last_run
    path = File.join(ROOT, '.last-scheduled-run')
    return nil unless File.exist?(path)

    Time.parse(File.read(path).strip)
  rescue StandardError
    begin
      File.mtime(path)
    rescue StandardError
      nil
    end
  end

  def scheduled_posts
    PathGlob.under(content_dir, '*', '*.json').filter_map do |path|
      post = JSON.parse(File.read(path, encoding: 'utf-8'))
      next unless post.is_a?(Hash) && post['state'] == 'draft' && post['scheduled']

      Time.parse(post['date'].to_s)
    rescue JSON::ParserError, ArgumentError, TypeError, SystemCallError
      # A post that cannot be read or dated is not a scheduling problem
      # and doctor has other checks for it -- but the rescue stays narrow
      # on purpose: a broad one here once hid a missing require, and the
      # queue silently read as empty.
      next
    end
  end

  def humanize_age(seconds)
    hours = (seconds / 3600).floor
    return t('age_minutes', count: (seconds / 60).floor) if hours < 1
    return t('age_hours', count: hours) if hours < 48

    t('age_days', count: (hours / 24).floor)
  end

  # --- media ---------------------------------------------------------

  # Where a photo was taken, in photos already published. New ones are
  # cleaned on the way into the archive (lib/exif_location.rb), but an
  # archive that existed before that has whatever its phone wrote, and
  # nothing about upgrading an engine should silently rewrite pictures
  # somebody already put on the web. So: counted here, cleaned only when
  # asked -- `./blog.sh doctor --strip-location`.
  #
  # Cheap enough to run every time: only the first pages of each file are
  # read, and 2962 photos took just over a second on the archive this was
  # written against.
  def check_media_location(root)
    found = located_media(root)
    return [] if found.nil?
    return [ok(t('media_location_clean'))] if found.empty?

    [warn(t('media_location', count: found.size), t('media_location_fix'))]
  end

  # nil when there is nothing to look at -- a fresh install has nothing to
  # say about it, and a green line claiming otherwise is noise.
  #
  # THE SOURCES, not the build. public.nosync is made from these two trees on
  # every build, so cleaning it achieves nothing: the next rebuild copies the
  # coordinates straight back out of the source, and in between doctor
  # reported the site clean. (Scanning it also counted every built photo
  # twice, once in each tree.) Cleaning the sources is what lasts -- the
  # build then carries it into public.nosync, which is what emit_copy's
  # modification-time check exists for.
  #
  # assets/ belongs here as much as media.nosync does: it is the documented
  # place a photo goes when it is part of the site rather than of a post --
  # the bio picture in the sidebar of every page comes from there.
  def located_media(root)
    dirs = [File.join(root, 'media.nosync'), File.join(root, 'assets')]
           .select { |d| File.directory?(d) }
    return nil if dirs.empty?

    dirs.flat_map do |dir|
      # By the first two bytes, not by the name. Every other half of this
      # feature is content-based -- ExifLocation.jpeg? tests the marker,
      # PostWriter strips whatever the bytes say is a JPEG, and
      # MediaDimensions::SYNONYMS lists .jpe and .jfif as spellings the
      # engine keeps on purpose -- so a photograph filed under one of
      # those was invisible to BOTH this report and its fixer, and doctor
      # said "no photo carries where it was taken" about an archive that
      # had some. Two bytes per file to ask; present? still reads its
      # 256 kB only for the files that really are JPEGs.
      PathGlob.under(dir, '**', '*').select do |path|
        File.file?(path) && ExifLocation.jpeg?(path) && ExifLocation.present?(path)
      end
    end
  rescue StandardError
    nil
  end

  # --- deploy --------------------------------------------------------

  # The icons tags may carry. Three ways to get this wrong, and all three
  # are silent: a name the engine does not have draws nothing, an entry
  # without a tag belongs to nobody, and an SVG written to another scale
  # sits crooked in a badge the size of two lines of text.
  def check_tag_icons(data)
    entries = SiteConfig::Chrome.list(data, 'tag_icons')
    return [] if entries.empty?

    # Sixty-odd names on one line is a wall, and this message exists to be
    # read at the moment somebody typed a name that is nearly right --
    # `bicycle` for `bike`. Eight to a row, indented under the sentence.
    known = Icons::NAMES.each_slice(8).map { |row| row.join(', ') }.join(",\n     ")
    findings = entries.filter_map do |entry|
      next warn(I18n.t('doctor.tag_icon_shape')) unless entry.is_a?(Hash)
      next warn(I18n.t('doctor.tag_icon_no_tag')) if entry['tag'].to_s.strip.empty?

      tag = entry['tag'].to_s
      if entry['icon_svg']
        svg = entry['icon_svg'].to_s
        # Icons.own_svg?, not a test of doctor's own -- the build refuses
        # exactly what this line calls undrawable, and the two used to
        # disagree in both directions at once.
        next warn(I18n.t('doctor.tag_icon_not_svg', tag: tag)) unless Icons.own_svg?(svg)
        next warn(I18n.t('doctor.tag_icon_scale', tag: tag)) unless svg.match?(/viewBox\s*=\s*["\']0 0 24 24/)
        # Said out loud rather than silently swallowed. The strip runs at
        # render whatever doctor thinks, so the page is safe either way --
        # but an icon that arrives carrying a handler is an icon somebody
        # copied from somewhere, and its owner is the one person who can
        # decide whether to keep using that source.
        next warn(I18n.t('doctor.tag_icon_stripped', tag: tag)) if Embed.without_scripts(svg) != svg
      elsif !Icons.find(entry['icon'])
        next warn(I18n.t('doctor.tag_icon_unknown', tag: tag, icon: entry['icon'].to_s,
                                                    known: known))
      end
      nil
    end
    return findings unless findings.empty?

    [ok(I18n.t('doctor.tag_icons_ok', count: entries.length))]
  end

  # A footer icon the engine does not have draws NOTHING -- social_icon
  # answers '' and the link goes out with an empty space where the icon
  # belongs. The tag icons have been checked since they existed; these
  # never were, and a typo in `icon:` is silent on the page and silent
  # here.
  def check_social_icons(data)
    SiteConfig::Chrome.list(data, 'social').filter_map { |entry| social_icon_finding(entry) }
  end

  # The footer's icons, given the same three questions the tag icons have
  # been asked since they existed. They are the identical field four lines
  # of code apart, and this one was answering none of them: junk in
  # `icon_svg` printed as words in the footer of every page, an entry with
  # no icon at all published an empty unclickable anchor, and an entry that
  # was not a mapping walked past here and took the BUILD down instead --
  # which is precisely the traceback docs/install.md promises doctor names
  # first.
  def social_icon_finding(entry)
    return warn(I18n.t('doctor.social_shape')) unless entry.is_a?(Hash)

    name = entry['name'].to_s
    if entry['icon_svg']
      svg = entry['icon_svg'].to_s
      return warn(I18n.t('doctor.social_icon_not_svg', name: name)) unless Icons.own_svg?(svg)
      return warn(I18n.t('doctor.social_icon_scale', name: name)) unless svg.match?(/viewBox\s*=\s*["']0 0 24 24/)
      return warn(I18n.t('doctor.social_icon_stripped', name: name)) if Embed.without_scripts(svg) != svg

      return nil
    end

    icon = entry['icon'].to_s
    return warn(I18n.t('doctor.social_icon_missing', name: name)) if icon.empty?
    return nil if SocialIcons::NAMES.include?(icon) || Icons.find(icon)

    # ⚠️ Both sets, because both are now accepted. Listing only the brand
    # marks told somebody who asked for `globe` -- which the engine draws
    # -- to go and write their own SVG for it.
    warn(I18n.t('doctor.social_icon_unknown', name: name, icon: icon,
                                              known: (SocialIcons::NAMES + Icons::NAMES)
                                                     .each_slice(8).map { |row| row.join(', ') }
                                                     .join(",\n     ")))
  end

  # A share list naming something the engine cannot draw is dropped in
  # silence -- the same hole check_social_icons was written to close, one
  # key over.
  def check_share(data)
    SiteConfig::Chrome.list(data, 'share').filter_map do |name|
      value = name.to_s.strip.downcase
      next if value.empty? || ShareTargets::NAMES.include?(value)

      warn(I18n.t('doctor.share_unknown', name: name.to_s,
                                          known: ShareTargets::NAMES.join(', ')))
    end
  end

  # site.skin: the look the site wears (skins/<name>.css). A name the
  # engine has no file for is worn as classic -- the build says so in a
  # line that scrolls past with the rest of its output, and this is where
  # somebody looks afterwards.
  def check_skin(data, root)
    name = dig(data, 'site', 'skin')
    return [] if name.nil? || name.to_s.strip.empty?

    word = name.to_s.strip
    # PathGlob: the root is a NAME. In an installation at `blog [1]` or
    # `blog {old}` a bare glob read the brackets as a pattern, found no
    # skin at all and called the one the build wears unknown.
    known = PathGlob.under(root, 'skins', '*.css').map { |f| File.basename(f, '.css') }.sort
    return [] if word.match?(/\A[a-z0-9-]{1,64}\z/) && known.include?(word)

    [warn(t('skin_unknown', name: word[0, 60], known: known.join(', ')), t('skin_unknown_fix'))]
  end

  # series_index: the page of every series. A section that is not a map
  # holds none of the three keys, and an order the build does not know is
  # read as the default -- newest first -- with nothing saying why.
  SERIES_INDEX_ORDERS = %w[newest oldest].freeze

  def check_series_index(data)
    section = dig(data, 'series_index')
    return [] if section.nil?
    return [error(t('series_index_shape', value: section.inspect[0, 60]), t('series_index_shape_fix'))] unless section.is_a?(Hash)

    order = section['order']
    return [] if order.nil? || SERIES_INDEX_ORDERS.include?(order.to_s.strip)

    [warn(t('series_index_order', value: order.to_s, known: SERIES_INDEX_ORDERS.join(', ')))]
  end

  # A key the engine has stopped reading. `write:` switched on the /write/
  # page, which 1.11 took out together with the SendPost shortcut: left in
  # the config it does nothing at all, and nothing else would ever say so
  # -- somebody reading the file years later would look for a page that
  # is not there. Present at all is enough, whatever it says.
  def check_retired_keys(data)
    return [] unless data.is_a?(Hash) && data.key?('write')

    [warn(t('write_retired'), t('write_retired_fix'))]
  end

  # What is in the trash, said out loud once in a while. Not an error: a
  # trash with posts in it is a trash doing its job, and `restore` is the
  # reason it exists. But nothing on the site ever mentions it, so it grew
  # for years on the installation this engine was built around and the only
  # way to see that was `du` on the server. A note here is how somebody
  # remembers the command exists.
  # A pairing code that nobody used leaves its line in authorized_keys
  # when the terminal that showed it was closed rather than left to finish.
  # sshd has refused that key since its minute passed, so nothing is open
  # -- but it is a line in the file that decides who may log in, and
  # somebody reading that file should not have to work out what it is.
  # Silent when there is none, and when the file cannot be read at all:
  # an account with no authorized_keys has no leftovers in it.
  def check_pairing(root)
    require_relative 'pairing'
    count = begin
      Pairing.leftovers(root: root)
    rescue SystemCallError, ArgumentError, Pairing::Refused
      # ...and a key file whose path cannot be expanded: pair says so itself.
      0
    end
    return [] if count.zero?

    [warn(I18n.t('doctor.pairing_leftover', count: count, path: Pairing.keys_file), I18n.t('doctor.pairing_leftover_fix'))]
  end

  def check_trash(root)
    dir = File.join(root, 'trash')
    return [] unless Dir.exist?(dir)

    # By directory rather than by post.json: `check --repair` sets a stray
    # media file aside in here, without a post beside it, and doctor said
    # nothing at all about a trash holding only those.
    held = Dir.children(dir).sort.flat_map do |name|
      path = File.join(dir, name)
      next [] unless File.directory?(path)
      next [path] unless name.match?(/\A\d{4}\z/)

      Dir.children(path).map { |slug| File.join(path, slug) }.select { |d| File.directory?(d) }
    end
    return [] if held.empty?

    bytes = PathGlob.under(dir, '**', '*').sum { |f| File.file?(f) ? File.size(f) : 0 }
    [warn(I18n.t('doctor.trash_holds', count: held.length, size: FileSize.human(bytes)))]
  end

  def check_deploy(root = ROOT)
    name = ENV['DEPLOY_BACKEND'].to_s

    # An unset DEPLOY_BACKEND means Surfer -- that is the compatibility
    # default from before backends existed, and it is right. But an
    # install with no backend named AND no Surfer values set has not
    # half-configured Surfer, it has not chosen at all, and saying
    # "the surfer backend is missing SURFER_URL" to somebody who just
    # answered "nowhere yet" is an answer to a question they didn't ask.
    if name.empty? && BACKEND_VALUES['surfer'].all? { |v| ENV[v].to_s.empty? }
      return [warn(t('backend_unset'), t('backend_unset_fix'))]
    end

    name = 'surfer' if name.empty?

    unless DeployBackend::BACKENDS.key?(name)
      return [error(t('backend_unknown', name: name), t('backend_unknown_fix', known: DeployBackend::BACKENDS.keys.join(', ')))]
    end

    missing = BACKEND_VALUES.fetch(name, []).select { |v| ENV[v].to_s.empty? }
    missing << 'SURFER_USERNAME + SURFER_PASSWORD' if name == 'surfer' && ::Surfer.sign_in.nil?
    # A backend can be fully configured and still refuse to run: an
    # unmatched quote in its extra switches aborts every deploy. doctor
    # exists so that the state of an install is known before the deploy
    # that needs it, so it must not tick a line that will stop on sight.
    backend = DeployBackend::BACKENDS[name]
    trouble = backend.respond_to?(:problem) ? backend.problem : nil
    return [error(trouble, backend.respond_to?(:problem_fix) ? backend.problem_fix : I18n.t('cli.deploy_args_fix'))] if trouble

    program_trouble = check_backend_program(name, root)
    return program_trouble if program_trouble

    # A token still signs in to Surfer 6, so it is not an error -- but
    # Cloudron updates its apps by itself, and the day it brings Surfer 7
    # every deploy stops on 401 (September 2026).
    if missing.empty? && name == 'surfer' && ::Surfer.sign_in == :token
      return [ok(t('backend_ok', name: name)), warn(t('surfer_token_only'), t('surfer_token_only_fix'))]
    end
    return [ok(t('backend_ok', name: name))] if missing.empty?

    # Not an error: an unconfigured backend is the documented state of a
    # local-only install, where deploy skips out loud and exits 0.
    [warn(t('backend_incomplete', name: name, values: missing.join(', ')), t('backend_incomplete_fix'))]
  end

  # nil when the backend's program is there and can do its job, otherwise
  # the one finding that says why not. Asked before the values: somebody
  # who has chosen rsync and not yet filled RSYNC_TARGET is better told now
  # that rsync is not installed than after they have filled it in.
  def check_backend_program(name, root)
    program = BACKEND_PROGRAMS[name]
    return nil unless program

    path = find_program(program)
    unless path
      fix = name == 'rclone' ? t('program_missing_fix_rclone') : t('program_missing_fix', program: program)
      return [error(t('program_missing', name: name, program: program), fix)]
    end
    return nil unless name == 'rclone' && snap_program?(path)

    # The rclone snap is not the rclone project's, and it is confined: it
    # reads your home directory and nothing else, so a site in /srv or
    # /var/www fails every deploy with "no such file or directory" about a
    # file that is plainly there, and one under ~/.hidden with "permission
    # denied" (both reproduced, Ubuntu 22.04, snap rclone 1.75.1).
    # The build as well as the site: a public.nosync linked out of home is
    # where rclone actually reads, and the site around it being in home
    # does not bring it back in.
    [root, File.join(root, 'public.nosync')].each do |dir|
      next unless dir == root || File.exist?(dir)

      place = resolved_path(dir)
      next if snap_can_read?(place)

      return [error(t('rclone_snap_confined', path: path, dir: place), t('rclone_snap_confined_fix'))]
    end
    nil
  end

  # The full path of a program the way the shell would find it, or nil.
  # Walked by hand rather than asking `which`, which is not on every
  # system and says "not found" in a dozen different ways.
  def find_program(program, search = ENV['PATH'])
    search.to_s.split(File::PATH_SEPARATOR).each do |dir|
      next if dir.empty?

      candidate = File.join(dir, program)
      return candidate if File.file?(candidate) && File.executable?(candidate)
    end
    nil
  end

  # A snap is started through /snap/bin, whose entries are links to
  # /usr/bin/snap -- either end gives it away.
  def snap_program?(path)
    return true if path.start_with?('/snap/')

    File.realpath(path).end_with?('/bin/snap')
  rescue SystemCallError
    false
  end

  # What snapd's `home` interface lets a snap read: anything under the home
  # directory whose first step below it is not hidden (~/blog is readable,
  # ~/.local/blog is not). Everything outside home is out of reach.
  def snap_can_read?(dir, home = ENV['HOME'])
    return true if home.to_s.empty?

    home = resolved_path(home)
    dir = resolved_path(dir)
    return true if dir == home
    return false unless dir.start_with?("#{home}/")

    !dir.delete_prefix("#{home}/").start_with?('.')
  end

  # The confinement judges the path the kernel opens, so a site reached
  # through a link from home into /srv is still in /srv.
  def resolved_path(path)
    File.realpath(File.expand_path(path))
  rescue SystemCallError
    File.expand_path(path)
  end

  # --- online --------------------------------------------------------

  # Everything that needs the network, and nothing that doesn't. Failures
  # here are warnings, never errors: a host being down right now says
  # nothing about whether the config is right.
  def check_online(data, root = ROOT)
    require_relative 'feed_http'
    findings = []

    urls = {}
    widgets = data['widgets']
    if widgets.is_a?(Hash)
      widgets.each do |name, conf|
        next unless conf.is_a?(Hash)

        url = conf['feed_url']
        urls[t('widget_label', name: name)] = url if url
      end
    end
    src = dig(data, 'analytics', 'src')
    urls[t('analytics_label')] = src if src

    # The commits widget identifies itself by instance + username rather
    # than by a feed_url, so the loop above never saw it -- the one widget
    # 1.4 added was the one --online did not reach. Its address is built the
    # way the fetcher builds it (lib/commits_fetcher.rb), not by a second
    # copy of the rule, and only for a forge: GitHub is the default and
    # answers whether or not the username exists, so asking it proves
    # nothing a config check has not already proven.
    commits = dig(data, 'widgets', 'commits')
    if commits.is_a?(Hash)
      instance = commits['instance'].to_s.strip
      user = ForgeAddress.username(commits['username'])
      base = instance.empty? ? nil : ForgeAddress.base(instance)
      if base && user
        urls[t('widget_label', name: 'commits')] =
          "#{base}/api/v1/users/#{user}/activities/feeds?only-performed-by=true&limit=1"
      end
    end

    urls.each do |label, url|
      FeedHttp.get(url)
      findings << ok(t('online_ok', label: label))
    rescue StandardError => e
      findings << warn(t('online_failed', label: label, url: url, message: e.message.to_s.lines.first.to_s.strip))
    end

    findings.concat(check_online_network(data))
    findings.concat(check_online_thread_readable(data))
    findings.concat(check_online_approval(data))
    findings.concat(check_online_deploy(root, data))
    findings
  end

  # Whether a newer release of the engine is out (#87) -- lib/engine_update.rb
  # says why by version and not by commit. Never more than a warning, and
  # a copy that is no clone is said in a sentence, not warned about.
  def check_engine_update(root = ROOT)
    require_relative 'engine_update'
    state, *rest = EngineUpdate.status(root)
    said = rest.first.to_s.empty? ? '?' : rest.first
    case state
    when :not_a_clone then [ok(t('engine_update_not_a_clone'))]
    when :unreadable then [warn(t('engine_update_unreadable', message: said))]
    when :unanswered then [warn(t('engine_update_unanswered', message: said))]
    when :no_tags then [ok(t('engine_update_no_tags'))]
    when :current then [ok(t('engine_update_current', current: rest.first))]
    else
      newest, current, place = rest
      fix = case place
            when :main then t('engine_update_fix_main')
            when :tag then t('engine_update_fix_tag', newest: newest)
            when :detached then t('engine_update_fix_detached', newest: newest)
            else t('engine_update_fix_branch', branch: place, newest: newest)
            end
      [warn(t('engine_update_newer', newest: newest, current: current), fix)]
    end
  end

  # What a host serves ahead of index.html: shared hosting lists the PHP
  # front page first in its DirectoryIndex.
  INDEX_SHADOWS = %w[index.php].freeze

  # How many foreign names a finding spells out before it only counts.
  FOREIGN_SHOWN = 10

  # Whether the deploy target answers, and what stands in its root that
  # this site does not put there -- the files an earlier site leaves
  # behind. A deploy never deletes what it did not write, so they stay,
  # and a host serves index.php before index.html: the new site is
  # uploaded and the old front page goes on being what people see.
  #
  # Only when the offline check has nothing against the backend: an
  # unchosen, unknown, unfinished or uninstalled one is reported there,
  # and asking it over the network could only repeat that less clearly.
  # The listing got in with the token after the password was not taken: a
  # Surfer older than 7. Nothing is wrong -- the deploy goes on the same
  # way -- but whoever just filled in the password should hear why it is
  # not the one being used yet.
  def check_online_deploy(root, data = nil)
    findings = online_deploy_target(root, data)
    return findings unless deploy_backend_name.to_s.then { |n| n.empty? || n == 'surfer' } && ::Surfer.fell_back?
    # Only when the token then got in: beside "the token was refused" a
    # note saying "nothing to do" contradicted it (fleet, 26. 9. 2026).
    return findings if findings.any?(&:error?)

    findings + [warn(t('surfer_fell_back'), t('surfer_fell_back_fix'))]
  end

  def online_deploy_target(root, data)
    name = deploy_backend_name
    backend = name && DeployBackend::BACKENDS[name]
    return [] unless backend&.configured?
    return [] if backend.respond_to?(:problem) && backend.problem
    return [] if BACKEND_PROGRAMS[name] && !find_program(BACKEND_PROGRAMS[name])

    # Where the listing looked: sftp's target is only the login, and the
    # directory is half of the answer.
    where = backend.respond_to?(:location) ? backend.location : backend.target
    begin
      entries = backend.list_root
    rescue DeployBackend::Listing::Missing
      return [warn(t('deploy_target_missing', target: where), t('deploy_target_missing_fix'))]
    rescue ::Surfer::Unauthorized => e
      # It answered -- with no. Every deploy will get the same answer, so
      # this one is an error, and its sentence already says what to do.
      return [error(e.message)]
    rescue StandardError => e
      return [warn(t('deploy_target_failed', target: where,
                                             message: e.message.to_s.lines.first.to_s.strip.sub(/\.\z/, '')))]
    end
    return [ok(t('deploy_target_answers', target: where))] if entries.nil?

    ours = site_root_names(root, backend) + kept_names(data || load_site_yml(root).first)
    foreign = entries.reject { |entry_name, _| ours.include?(entry_name) }
                     .map { |entry_name, dir| dir ? "#{entry_name}/" : entry_name }
                     .sort
    return [ok(t('deploy_target_clean', target: where))] if foreign.empty?

    shown = foreign.first(FOREIGN_SHOWN).join(', ')
    shown += t('deploy_target_more', count: foreign.size - FOREIGN_SHOWN) if foreign.size > FOREIGN_SHOWN
    # The index.php sentence only where there is one: said about every
    # stray file, it sent the second trial hunting for a file that was not
    # there (25. 9. 2026).
    shadowing = foreign.find { |entry_name| INDEX_SHADOWS.include?(entry_name) }
    fix = [shadowing && t('deploy_target_foreign_index', name: shadowing), t('deploy_target_foreign_fix')].compact.join(' ')
    [warn(t('deploy_target_foreign', target: where, count: foreign.size, names: shown), fix)]
  end

  # What stands in the target's root on purpose although the build does
  # not put it there: `deploy.keep` in site.yml -- screenshots an issue
  # links to, a file a search console asked for -- and .well-known/, where
  # a host keeps its certificate challenge, always. Exact names, the way
  # the listing prints them; a trailing slash is allowed and means nothing.
  # Only doctor reads it: a deploy never deletes what it did not write, so
  # there is nothing for the list to protect -- it only stops a warning
  # nobody acts on from teaching its reader to skip the one that matters.
  ALWAYS_KEPT = %w[.well-known].freeze

  def kept_names(data)
    keep = dig(data, 'deploy', 'keep')
    listed = keep.is_a?(Array) ? keep.filter_map { |entry| keep_name(entry) } : []
    ALWAYS_KEPT + listed
  end

  # A name in the root, or nil for anything that is not one: a path with a
  # directory in it, a pattern, a non-string.
  def keep_name(entry)
    return nil unless entry.is_a?(String)

    name = entry.strip.delete_prefix('/').delete_suffix('/')
    return nil if name.empty? || name.include?('/') || name.match?(/[*?\[\]]/)

    name
  end

  # deploy.keep written the way it means: a list of names. What is not
  # one is said here, offline, because the online check would only skip
  # it -- and a pattern that silently matches nothing leaves the warning
  # it was written to quiet exactly where it was.
  def check_deploy_keep(data)
    return [] unless data.is_a?(Hash) && data.key?('deploy')

    section = data['deploy']
    return [warn(t('deploy_keep_shape'), t('deploy_keep_fix'))] unless section.nil? || section.is_a?(Hash)

    keep = section.is_a?(Hash) ? section['keep'] : nil
    return [] if keep.nil?
    return [warn(t('deploy_keep_shape'), t('deploy_keep_fix'))] unless keep.is_a?(Array)

    bad = keep.reject { |entry| keep_name(entry) }.map { |entry| entry.is_a?(String) ? entry : entry.inspect }
    return [] if bad.empty?

    [warn(t('deploy_keep_invalid', entries: bad.join(', ')), t('deploy_keep_fix'))]
  end

  # The backend DEPLOY_BACKEND names, Surfer when it is unset but Surfer's
  # values are there (the compatibility default), nil when nothing is
  # chosen or the name is not a backend.
  def deploy_backend_name
    name = ENV['DEPLOY_BACKEND'].to_s
    if name.empty?
      return nil if BACKEND_VALUES['surfer'].all? { |v| ENV[v].to_s.empty? }

      name = 'surfer'
    end
    DeployBackend::BACKENDS.key?(name) ? name : nil
  end

  # The top-level names this site puts on a target: what the build holds
  # now, and what the manifest says an earlier deploy put there (a page
  # since deleted is still the site's own, waiting for --prune, not
  # somebody else's). Before the first build and the first deploy there
  # is nothing, and then everything on the target is foreign -- which is
  # exactly the moment the question matters.
  def site_root_names(root, backend)
    names = []
    public_dir = File.join(root, 'public.nosync')
    names.concat(Dir.children(public_dir)) if File.directory?(public_dir)
    manifest = File.join(root, ".deploy_manifest#{backend.manifest_suffix}.json")
    if File.file?(manifest)
      begin
        data = JSON.parse(File.read(manifest, encoding: 'utf-8'))
        names.concat(data.keys.reject { |k| k == '_target' }.map { |k| k.split('/').first }) if data.is_a?(Hash)
      rescue JSON::ParserError, SystemCallError
        nil
      end
    end
    names.uniq
  end

  # Whether the credentials can actually see which replies the author
  # favourited -- the one moderation failure that looks like success from
  # every other angle (see PostStats.approval_probe).
  def check_online_approval(data)
    approval = dig(data, 'comments', 'approval').to_s.strip.downcase
    return [] unless %w[fav favourite favorite].include?(approval)

    # The one require of lib/post_stats.rb used to sit inside
    # check_online_thread_readable, behind its early returns -- so on a
    # site where that check bows out, this one died on an uninitialized
    # constant instead of answering the question it exists for. It is
    # required here as well, where it is used.
    require_relative 'post_stats'

    # The newest announcement the token can actually be tested against: a
    # Mastodon entry on the configured instance (a foreign one is refused
    # by approval_probe, and testing there is meaningless anyway), or a
    # Bluesky entry of this account. Only the network the site announces on
    # now: after a switch the newest post can be the other network's, and
    # it answered about a Bluesky password on a Mastodon site (fleet over
    # 1.12.3). Falling back to the plain newest only when there is no
    # same-host candidate, so the message is still about a real post.
    network = if dig(data, 'mastodon', 'instance') then :mastodon
              elsif dig(data, 'bluesky', 'handle') then :bluesky
              end
    entries = PostStats.entries.select { |e| e[:kind] == network }
    testable = entries.reject do |e|
      e[:kind] == :mastodon ? PostStats.foreign_host?(PostStats.parse_toot_url(e[:key])&.dig(:instance)) : PostStats.foreign_skeet?(e[:key])
    end
    entry = (testable.max_by { |e| e[:date].to_s } || entries.max_by { |e| e[:date].to_s })
    return [warn(t('approval_probe_nothing'))] unless entry

    case PostStats.approval_probe(entry)
    when :ok then [ok(t('approval_probe_ok'))]
    else [error(t('approval_probe_blind'), t('approval_probe_blind_fix'))]
    end
  rescue StandardError => e
    [warn(t('approval_probe_failed', message: e.message.to_s.lines.first.to_s.strip))]
  end

  # Can a VISITOR's browser read the thread? With moderation off that is
  # the whole mechanism: the page fetches /context itself, with no token,
  # because there is no way to put one in a browser. Mastodon answers such
  # a request; GoToSocial refuses it outright (every one of its four
  # require* flags is on, with nothing to configure), and a Mastodon in
  # secure mode does the same -- so the comments section stays empty and
  # the page says nothing about why.
  #
  # Asked as a CAPABILITY, never by the name of the software: "is this
  # server one that lets anonymous readers in" is the question, and
  # nodeinfo does not answer it.
  def check_online_thread_readable(data)
    return [] unless dig(data, 'mastodon', 'instance')
    return [] if SiteConfig.comments_approval # moderated: a cron reads it WITH a token

    sample = newest_announced_post
    return [] unless sample

    require_relative 'post_stats'
    parsed = PostStats.parse_toot_url(sample)
    return [] unless parsed

    require 'net/http'
    # The same scheme the announcement itself carries, because that is the
    # address a reader's browser would go to.
    scheme = sample.to_s.start_with?('http://') ? 'http' : 'https'
    uri = URI("#{scheme}://#{parsed[:instance]}/api/v1/statuses/#{parsed[:id]}/context")
    req = Net::HTTP::Get.new(uri)
    req['User-Agent'] = FeedHttp::USER_AGENT
    res = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https',
                          open_timeout: 10, read_timeout: 15) { |h| h.request(req) }

    case res
    when Net::HTTPSuccess
      [ok(t('thread_public', instance: parsed[:instance]))]
    when Net::HTTPUnauthorized, Net::HTTPForbidden
      [error(t('thread_closed', instance: parsed[:instance]), t('thread_closed_fix'))]
    else
      [warn(t('thread_unchecked', instance: parsed[:instance], code: res.code))]
    end
  rescue StandardError => e
    [warn(t('thread_unchecked', instance: dig(data, 'mastodon', 'instance'),
                                code: e.message.to_s.lines.first.to_s.strip))]
  end

  # The most recent published post that carries an announcement address --
  # the one a reader is most likely to be looking at.
  def newest_announced_post
    PathGlob.under(content_dir, '*', '*.json').sort.reverse_each do |file|
      post = begin
        JSON.parse(File.read(file, encoding: 'utf-8'))
      rescue StandardError
        next
      end
      next unless post.is_a?(Hash) && post['state'].to_s != 'draft'
      next if post['mastodon_url'].to_s.empty?

      return post['mastodon_url']
    end
    nil
  end

  def check_online_network(data)
    return check_online_bluesky(data) if dig(data, 'bluesky', 'handle')

    instance = dig(data, 'mastodon', 'instance')
    token = ENV['MASTODON_ACCESS_TOKEN'].to_s
    return [] if instance.nil? || token.empty?

    require 'net/http'
    uri = URI("https://#{instance}/api/v1/accounts/verify_credentials")
    req = Net::HTTP::Get.new(uri)
    req['Authorization'] = "Bearer #{token}"
    req['User-Agent'] = FeedHttp::USER_AGENT
    res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 10, read_timeout: 15) { |h| h.request(req) }

    case res
    when Net::HTTPSuccess
      handle = (JSON.parse(res.body)['acct'] rescue nil)
      [ok(t('token_ok', handle: handle ? "@#{handle}@#{instance}" : instance))]
    when Net::HTTPUnauthorized
      # The one online finding that IS an error: a revoked token is a
      # standing failure, not a transient one, and it is the exact
      # condition that silently stops every announcement.
      [error(t('token_invalid', instance: instance), t('token_invalid_fix'))]
    else
      [warn(t('token_unchecked', instance: instance, code: res.code))]
    end
  rescue StandardError => e
    [warn(t('token_unchecked', instance: instance, code: e.message.to_s.lines.first.to_s.strip))]
  end

  # The Bluesky half of the same check. Without it, --online said
  # "Announcing as <handle>" on the strength of the config alone -- under
  # a heading that promises the tokens were checked too -- so a revoked
  # app password read as healthy right up until an announcement silently
  # stopped going out. The session endpoint is what the poster itself
  # calls, so this fails exactly when announcing would.
  def check_online_bluesky(data)
    handle = dig(data, 'bluesky', 'handle')
    password = ENV['BLUESKY_APP_PASSWORD'].to_s
    return [] if handle.nil? || password.empty?

    require 'net/http'
    pds = (dig(data, 'bluesky', 'pds') || 'https://bsky.social').to_s.chomp('/')
    uri = URI("#{pds}/xrpc/com.atproto.server.createSession")
    req = Net::HTTP::Post.new(uri)
    req['Content-Type'] = 'application/json'
    req['User-Agent'] = FeedHttp::USER_AGENT
    req.body = JSON.generate('identifier' => handle, 'password' => password)
    res = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https',
                          open_timeout: 10, read_timeout: 15) { |h| h.request(req) }

    case res
    when Net::HTTPSuccess then [ok(t('token_ok', handle: "@#{handle}"))]
    when Net::HTTPUnauthorized, Net::HTTPBadRequest
      [error(t('token_invalid', instance: handle), t('token_invalid_bluesky_fix'))]
    else
      [warn(t('token_unchecked', instance: handle, code: res.code))]
    end
  rescue StandardError => e
    [warn(t('token_unchecked', instance: handle, code: e.message.to_s.lines.first.to_s.strip))]
  end
end
