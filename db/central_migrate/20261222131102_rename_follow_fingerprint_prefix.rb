# A follow's fingerprint is the head commit of a repository on any git host now, so its prefix is
# "git:" and not "github:" (Follows::Fingerprint).
class RenameFollowFingerprintPrefix < ActiveRecord::Migration[8.1]
  # safety_assured: an UPDATE of one short column in a small table (one row per follow).
  def up
    safety_assured { execute("UPDATE follows SET fingerprint = 'git:' || substr(fingerprint, 8) WHERE fingerprint LIKE 'github:%'") }
  end

  def down
    safety_assured { execute("UPDATE follows SET fingerprint = 'github:' || substr(fingerprint, 5) WHERE fingerprint LIKE 'git:%'") }
  end
end
