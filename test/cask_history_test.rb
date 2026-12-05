# frozen_string_literal: true

require "minitest/autorun"
require "time"
require "safe/cask_history"

class CaskHistoryTest < Minitest::Test
  FakeTap = Struct.new(:remote_repository)
  FakeCask = Struct.new(:tap, :ruby_source_path)

  CHECKSUM_A = "6f6376c6ed2960ea8a963cd7387ec9d76e3f629125bc33d1fdcd7eb7012f7bbf"
  CHECKSUM_B = "01172f37db8543edb102e5cb5c64101c9f4686630804d49b419aa07b23a69996"

  def test_selects_latest_safe_intermediate_version_by_version_introduction_date
    commits = [
      commit("sha-4", "2026-05-26T22:48:11Z"),
      commit("sha-3-edit", "2026-05-21T17:21:02Z"),
      commit("sha-3", "2026-05-15T16:55:56Z"),
      commit("sha-2", "2026-04-28T17:06:25Z"),
      commit("sha-1", "2026-04-01T12:00:00Z"),
    ]
    contents = {
      "sha-4" => cask_content("4.0"),
      "sha-3-edit" => cask_content("3.0"),
      "sha-3" => cask_content("3.0"),
      "sha-2" => cask_content("2.0"),
      "sha-1" => cask_content("1.0"),
    }

    resolution = history(commits, contents).resolve(
      cask: fake_cask,
      installed_versions: ["1.0"],
      latest_version: "4.0",
      cutoff: Time.parse("2026-05-18T00:00:00Z"),
    )

    assert_equal "4.0", resolution.latest_ref.version
    assert_equal "2026-05-26T22:48:11Z", resolution.latest_ref.publication_date
    assert_equal "3.0", resolution.target_ref.version
    assert_equal "sha-3", resolution.target_ref.commit_sha
    assert_equal "2026-05-15T16:55:56Z", resolution.target_ref.publication_date
  end

  def test_skips_unverified_commits
    commits = [
      commit("sha-3", "2026-05-15T16:55:56Z", verified: false),
      commit("sha-2", "2026-04-28T17:06:25Z"),
      commit("sha-1", "2026-04-01T12:00:00Z"),
    ]
    contents = {
      "sha-3" => cask_content("3.0"),
      "sha-2" => cask_content("2.0"),
      "sha-1" => cask_content("1.0"),
    }

    resolution = history(commits, contents).resolve(
      cask: fake_cask,
      installed_versions: ["1.0"],
      latest_version: "3.0",
      cutoff: Time.parse("2026-05-18T00:00:00Z"),
    )

    assert_nil resolution.latest_ref
    assert_equal "2.0", resolution.target_ref.version
  end

  def test_stops_before_installed_version
    commits = [
      commit("sha-4", "2026-05-26T22:48:11Z"),
      commit("sha-3", "2026-05-15T16:55:56Z"),
      commit("sha-2", "2026-04-28T17:06:25Z"),
    ]
    contents = {
      "sha-4" => cask_content("4.0"),
      "sha-3" => cask_content("3.0"),
      "sha-2" => cask_content("2.0"),
    }

    resolution = history(commits, contents).resolve(
      cask: fake_cask,
      installed_versions: ["3.0"],
      latest_version: "4.0",
      cutoff: Time.parse("2026-05-18T00:00:00Z"),
    )

    assert_equal "4.0", resolution.latest_ref.version
    assert_nil resolution.target_ref
  end

  def test_uses_current_architecture_block
    commits = [commit("sha-1", "2026-05-15T16:55:56Z")]
    contents = {
      "sha-1" => <<~RUBY,
        cask "ngrok" do
          on_arm do
            version "3.39.2,c2kYG4NCXNy,a"
            sha256 "arm-sha"
          end
          on_intel do
            version "3.39.2,6mp4z58YGV3,a"
            sha256 "intel-sha"
          end
        end
      RUBY
    }

    resolution = history(commits, contents, arm: false).resolve(
      cask: fake_cask,
      installed_versions: ["3.39.1,intel,a"],
      latest_version: "3.39.2,6mp4z58YGV3,a",
      cutoff: Time.parse("2026-05-18T00:00:00Z"),
    )

    assert_equal "3.39.2,6mp4z58YGV3,a", resolution.target_ref.version
  end

  def test_installs_the_newest_file_of_a_version_whose_checksum_matches_the_oldest
    commits = [
      commit("sha-3-migrated", "2026-05-21T17:21:02Z"),
      commit("sha-3", "2026-05-15T16:55:56Z"),
      commit("sha-2", "2026-04-28T17:06:25Z"),
    ]
    contents = {
      "sha-3-migrated" => cask_content("3.0", sha256: CHECKSUM_A, url_options: ""),
      "sha-3" => cask_content("3.0", sha256: CHECKSUM_A.upcase, url_options: ", verified: \"example.com/\""),
      "sha-2" => cask_content("2.0", sha256: CHECKSUM_B),
    }

    target = resolve_target(commits, contents)

    assert_equal "3.0", target.version
    assert_equal "2026-05-15T16:55:56Z", target.publication_date
    assert_equal "sha-3-migrated", target.commit_sha
    assert_equal contents["sha-3-migrated"], target.content
  end

  def test_keeps_the_oldest_file_of_a_version_when_a_later_file_changes_the_checksum
    commits = [
      commit("sha-3-rereleased", "2026-05-21T17:21:02Z"),
      commit("sha-3", "2026-05-15T16:55:56Z"),
      commit("sha-2", "2026-04-28T17:06:25Z"),
    ]
    contents = {
      "sha-3-rereleased" => cask_content("3.0", sha256: CHECKSUM_B),
      "sha-3" => cask_content("3.0", sha256: CHECKSUM_A),
      "sha-2" => cask_content("2.0", sha256: CHECKSUM_B),
    }

    target = resolve_target(commits, contents)

    assert_equal "2026-05-15T16:55:56Z", target.publication_date
    assert_equal "sha-3", target.commit_sha
    assert_equal contents["sha-3"], target.content
  end

  def test_keeps_the_oldest_file_of_a_version_without_checksums
    commits = [
      commit("sha-3-edit", "2026-05-21T17:21:02Z"),
      commit("sha-3", "2026-05-15T16:55:56Z"),
    ]
    contents = {
      "sha-3-edit" => cask_content("3.0", sha256: ":no_check", url_options: ""),
      "sha-3" => cask_content("3.0", sha256: ":no_check"),
    }

    target = resolve_target(commits, contents)

    assert_equal "sha-3", target.commit_sha
    assert_equal contents["sha-3"], target.content
  end

  private

  def resolve_target(commits, contents)
    history(commits, contents).resolve(
      cask: fake_cask,
      installed_versions: [],
      latest_version: "3.0",
      cutoff: Time.parse("2026-06-01T00:00:00Z"),
    ).target_ref
  end

  def fake_cask
    FakeCask.new(FakeTap.new("Homebrew/homebrew-cask"), "Casks/n/ngrok.rb")
  end

  def history(commits, contents, arm: true)
    Safe::CaskHistory.new(
      fetch_commits_page: lambda { |repo:, path:, page:|
        assert_equal "Homebrew/homebrew-cask", repo
        assert_equal "Casks/n/ngrok.rb", path
        page == 1 ? commits : []
      },
      fetch_cask_content: lambda { |repo:, commit_sha:, path:|
        assert_equal "Homebrew/homebrew-cask", repo
        assert_equal "Casks/n/ngrok.rb", path
        contents[commit_sha]
      },
      arm: arm,
    )
  end

  def commit(sha, date, verified: true, reason: "valid")
    {
      "sha" => sha,
      "commit" => {
        "committer" => { "date" => date },
        "verification" => { "verified" => verified, "reason" => reason },
      },
    }
  end

  def cask_content(version, sha256: '"abc123"', url_options: nil)
    sha256 = %("#{sha256}") if sha256.match?(/\A\h+\z/)
    url = url_options.nil? ? "" : %(\n  url "https://example.com/ngrok-\#{version}.zip"#{url_options})
    <<~RUBY
      cask "ngrok" do
        version "#{version}"
        sha256 #{sha256}#{url}
      end
    RUBY
  end
end
