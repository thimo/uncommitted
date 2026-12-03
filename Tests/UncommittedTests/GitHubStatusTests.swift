import Foundation
import UncommittedCore

enum GitHubStatusTests {
    static func register() {
        registerRemoteParserTests()
        registerBotAuthorTests()
        registerAggregateTests()
        registerPRClassifierTests()
        registerPRAttentionTests()
        registerSummariesFixtureTests()
        registerIssueSummariesFixtureTests()
        registerIssueSummaryIsIgnoredTests()
        registerIssueCountTests()
        registerLegacyCacheTests()
        registerPRReasonLabelTests()
        registerPrimaryCloneTests()
        registerDeploymentLagTests()
    }

    // MARK: - Deployment lag

    private static func deployments(head: String? = "head1", nodes: String) -> GitHubAPI.DeploymentsResponse {
        let ref = head.map { "{\"name\":\"main\",\"target\":{\"oid\":\"\($0)\"}}" } ?? "null"
        let json = "{\"data\":{\"repository\":{\"defaultBranchRef\":\(ref),\"deployments\":{\"nodes\":[\(nodes)]}}}}"
        return try! JSONDecoder().decode(GitHubAPI.DeploymentsResponse.self, from: Data(json.utf8))
    }

    private static func registerDeploymentLagTests() {
        test("Deployments/newestFailed_olderSucceeded_usesOlder") {
            let r = deployments(nodes: """
            {"commitOid":"c3","latestStatus":{"state":"FAILURE"}},
            {"commitOid":"c2","latestStatus":{"state":"SUCCESS"}},
            {"commitOid":"c1","latestStatus":{"state":"SUCCESS"}}
            """)
            try expectEqual(GitHubAPI.deploymentFacts(from: r),
                            .deployed(sha: "c2", defaultBranch: "main", headOid: "head1"))
        }

        test("Deployments/noNodes_isNone") {
            try expectEqual(GitHubAPI.deploymentFacts(from: deployments(nodes: "")), .none)
        }

        test("Deployments/noSuccessfulNode_isNone") {
            let r = deployments(nodes: """
            {"commitOid":"c2","latestStatus":{"state":"IN_PROGRESS"}},
            {"commitOid":"c1","latestStatus":{"state":"FAILURE"}}
            """)
            try expectEqual(GitHubAPI.deploymentFacts(from: r), .none)
        }

        test("Deployments/nullLatestStatus_isSkipped") {
            let r = deployments(nodes: """
            {"commitOid":"c2","latestStatus":null},
            {"commitOid":"c1","latestStatus":{"state":"SUCCESS"}}
            """)
            try expectEqual(GitHubAPI.deploymentFacts(from: r),
                            .deployed(sha: "c1", defaultBranch: "main", headOid: "head1"))
        }

        test("Deployments/nullDefaultBranchRef_isNone") {
            let r = deployments(head: nil, nodes: "{\"commitOid\":\"c1\",\"latestStatus\":{\"state\":\"SUCCESS\"}}")
            try expectEqual(GitHubAPI.deploymentFacts(from: r), .none)
        }

        test("Deployments/deployedEqualsHead_reportsHeadOid") {
            // The fetch compares sha to headOid and skips the compare call.
            let r = deployments(nodes: "{\"commitOid\":\"head1\",\"latestStatus\":{\"state\":\"SUCCESS\"}}")
            try expectEqual(GitHubAPI.deploymentFacts(from: r),
                            .deployed(sha: "head1", defaultBranch: "main", headOid: "head1"))
        }

        test("GitHubRepoStatus/legacyCacheWithoutDeploymentLag_decodesToNil") {
            let json = "{\"ciStatus\":\"success\",\"fetchedAt\":\"2026-08-25T00:00:00Z\"}"
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let status = try decoder.decode(GitHubRepoStatus.self, from: Data(json.utf8))
            try expectNil(status.deploymentLag)
            try expectEqual(status.undeployedCommitCount, 0)
        }

        test("GitHubRepoStatus/deploymentLagRoundTrips") {
            let lag = DeploymentLag(aheadBy: 3, deployedSHA: "abc", defaultBranch: "main")
            let status = GitHubRepoStatus(deploymentLag: lag)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let back = try decoder.decode(GitHubRepoStatus.self, from: try encoder.encode(status))
            try expectEqual(back.deploymentLag, lag)
            try expectEqual(back.undeployedCommitCount, 3)
        }

        test("GitHubRepoStatus/withoutRemoteWideSignals_clearsDeploymentLag") {
            let status = GitHubRepoStatus(
                slug: "org/el",
                deploymentLag: DeploymentLag(aheadBy: 2, deployedSHA: "abc", defaultBranch: "main")
            )
            try expectNil(status.withoutRemoteWideSignals.deploymentLag)
        }
    }

    // MARK: - GitHubRemoteParser

    private static func registerRemoteParserTests() {
        test("GitHubRemoteParser/scpStyle_withDotGit") {
            let remote = GitHubRemoteParser.parse("git@github.com:thimo/uncommitted.git")
            try expectEqual(remote?.owner, "thimo")
            try expectEqual(remote?.repo, "uncommitted")
        }

        test("GitHubRemoteParser/scpStyle_withoutDotGit") {
            let remote = GitHubRemoteParser.parse("git@github.com:thimo/uncommitted")
            try expectEqual(remote?.owner, "thimo")
            try expectEqual(remote?.repo, "uncommitted")
        }

        test("GitHubRemoteParser/https_withDotGit") {
            let remote = GitHubRemoteParser.parse("https://github.com/sportcity-nl/electrolyte.git")
            try expectEqual(remote?.owner, "sportcity-nl")
            try expectEqual(remote?.repo, "electrolyte")
        }

        test("GitHubRemoteParser/https_withoutDotGit") {
            let remote = GitHubRemoteParser.parse("https://github.com/sportcity-nl/electrolyte")
            try expectEqual(remote?.owner, "sportcity-nl")
            try expectEqual(remote?.repo, "electrolyte")
        }

        test("GitHubRemoteParser/sshURL") {
            let remote = GitHubRemoteParser.parse("ssh://git@github.com/foo/bar.git")
            try expectEqual(remote?.owner, "foo")
            try expectEqual(remote?.repo, "bar")
        }

        test("GitHubRemoteParser/gitlabReturnsNil") {
            try expect(GitHubRemoteParser.parse("git@gitlab.com:foo/bar.git") == nil)
        }

        test("GitHubRemoteParser/genericHostReturnsNil") {
            try expect(GitHubRemoteParser.parse("https://example.com/foo/bar.git") == nil)
        }

        test("GitHubRemoteParser/emptyReturnsNil") {
            try expect(GitHubRemoteParser.parse("") == nil)
            try expect(GitHubRemoteParser.parse("   \n  ") == nil)
        }

        test("GitHubRemoteParser/malformedReturnsNil") {
            // Slug missing the second segment.
            try expect(GitHubRemoteParser.parse("git@github.com:foo.git") == nil)
            // Three-segment path isn't owner/repo.
            try expect(GitHubRemoteParser.parse("https://github.com/foo/bar/baz") == nil)
        }

        test("GitHubRemoteParser/caseInsensitiveHost") {
            let remote = GitHubRemoteParser.parse("git@GitHub.com:foo/bar.git")
            try expectEqual(remote?.owner, "foo")
            try expectEqual(remote?.repo, "bar")
        }
    }

    // MARK: - Bot author detection

    private static func registerBotAuthorTests() {
        test("isBotAuthor/userTypeBotWins") {
            try expect(GitHubAPI.isBotAuthor(login: "anyone", type: "Bot"))
            try expect(GitHubAPI.isBotAuthor(login: "ANYONE", type: "bot"))
        }

        test("isBotAuthor/dependabotLogin") {
            try expect(GitHubAPI.isBotAuthor(login: "dependabot", type: "User"))
            try expect(GitHubAPI.isBotAuthor(login: "Dependabot", type: nil))
        }

        test("isBotAuthor/renovateLogin") {
            try expect(GitHubAPI.isBotAuthor(login: "renovate", type: nil))
            try expect(GitHubAPI.isBotAuthor(login: "renovate-bot", type: nil))
        }

        test("isBotAuthor/githubActionsLogin") {
            try expect(GitHubAPI.isBotAuthor(login: "github-actions", type: nil))
        }

        test("isBotAuthor/bracketBotSuffix") {
            try expect(GitHubAPI.isBotAuthor(login: "dependabot[bot]", type: nil))
            try expect(GitHubAPI.isBotAuthor(login: "myorg-bot[bot]", type: nil))
        }

        test("isBotAuthor/normalUserIsHuman") {
            try expect(!GitHubAPI.isBotAuthor(login: "thimo", type: "User"))
            try expect(!GitHubAPI.isBotAuthor(login: "octocat", type: nil))
        }

        test("isBotAuthor/nilLoginIsHuman") {
            try expect(!GitHubAPI.isBotAuthor(login: nil, type: nil))
        }
    }

    // MARK: - aggregate(workflowRuns:)

    private static func registerAggregateTests() {
        test("aggregate/emptyArrayIsNone") {
            try expectEqual(GitHubAPI.aggregate(workflowRuns: []), .none)
        }

        test("aggregate/allSuccessIsSuccess") {
            let runs = [
                GitHubAPI.WorkflowRun(status: "completed", conclusion: "success"),
                GitHubAPI.WorkflowRun(status: "completed", conclusion: "neutral"),
                GitHubAPI.WorkflowRun(status: "completed", conclusion: "skipped"),
            ]
            try expectEqual(GitHubAPI.aggregate(workflowRuns: runs), .success)
        }

        test("aggregate/anyFailureIsFailure") {
            let runs = [
                GitHubAPI.WorkflowRun(status: "completed", conclusion: "success"),
                GitHubAPI.WorkflowRun(status: "completed", conclusion: "failure"),
            ]
            try expectEqual(GitHubAPI.aggregate(workflowRuns: runs), .failure)
        }

        test("aggregate/cancelledIsNotFailure") {
            let runs = [GitHubAPI.WorkflowRun(status: "completed", conclusion: "cancelled")]
            try expectEqual(GitHubAPI.aggregate(workflowRuns: runs), .success)
        }

        test("latestPerWorkflow/skipsCancelled") {
            // Seen live: re-running an older commit's Tests run cancelled
            // the newest one via the concurrency group.
            let runs = [
                GitHubAPI.WorkflowRun(name: "Tests", status: "completed", conclusion: "cancelled", workflowId: 1, runNumber: 11619),
                GitHubAPI.WorkflowRun(name: "Tests", status: "completed", conclusion: "success", workflowId: 1, runNumber: 11618),
                GitHubAPI.WorkflowRun(name: "Lint", status: "completed", conclusion: "cancelled", workflowId: 2, runNumber: 5),
            ]
            let latest = GitHubAPI.latestPerWorkflow(runs)
            try expectEqual(latest.map(\.runNumber), [11618])
        }

        test("aggregate/timedOutIsFailure") {
            let runs = [GitHubAPI.WorkflowRun(status: "completed", conclusion: "timed_out")]
            try expectEqual(GitHubAPI.aggregate(workflowRuns: runs), .failure)
        }

        test("aggregate/inProgressIsPending") {
            let runs = [
                GitHubAPI.WorkflowRun(status: "completed", conclusion: "success"),
                GitHubAPI.WorkflowRun(status: "in_progress", conclusion: nil),
            ]
            try expectEqual(GitHubAPI.aggregate(workflowRuns: runs), .pending)
        }

        test("aggregate/queuedIsPending") {
            let runs = [GitHubAPI.WorkflowRun(status: "queued", conclusion: nil)]
            try expectEqual(GitHubAPI.aggregate(workflowRuns: runs), .pending)
        }

        test("aggregate/failureBeatsPending") {
            let runs = [
                GitHubAPI.WorkflowRun(status: "in_progress", conclusion: nil),
                GitHubAPI.WorkflowRun(status: "completed", conclusion: "failure"),
            ]
            try expectEqual(GitHubAPI.aggregate(workflowRuns: runs), .failure)
        }

        test("aggregate/staleIsSuccess") {
            // Stale = re-run was skipped because nothing changed; treat
            // as success so we don't flag green builds as red.
            let runs = [GitHubAPI.WorkflowRun(status: "completed", conclusion: "stale")]
            try expectEqual(GitHubAPI.aggregate(workflowRuns: runs), .success)
        }

        test("latestPerWorkflow/keepsFirstPerId") {
            // API returns newest first; we should keep the newest entry
            // for each workflowId and drop earlier history.
            let runs = [
                GitHubAPI.WorkflowRun(name: "CI", status: "completed", conclusion: "success", workflowId: 1),
                GitHubAPI.WorkflowRun(name: "CI", status: "completed", conclusion: "failure", workflowId: 1),
                GitHubAPI.WorkflowRun(name: "Lint", status: "completed", conclusion: "success", workflowId: 2),
            ]
            let latest = GitHubAPI.latestPerWorkflow(runs)
            try expectEqual(latest.count, 2)
            try expectEqual(latest[0].conclusion, "success")
            try expectEqual(latest[1].name, "Lint")
        }

        test("latestPerWorkflow/highestRunNumberBeatsListOrder") {
            // Seen live: a stale API answer listing a June failure above
            // the current green run of the same workflow.
            let runs = [
                GitHubAPI.WorkflowRun(name: "Tests", status: "completed", conclusion: "failure", workflowId: 1, runNumber: 10622),
                GitHubAPI.WorkflowRun(name: "Lint", status: "completed", conclusion: "success", workflowId: 2, runNumber: 5),
                GitHubAPI.WorkflowRun(name: "Tests", status: "completed", conclusion: "success", workflowId: 1, runNumber: 11118),
            ]
            let latest = GitHubAPI.latestPerWorkflow(runs)
            try expectEqual(latest.map(\.runNumber), [11118, 5])
        }

        test("newestRuns/previousWinsWhenNewer") {
            let previous = [GitHubAPI.WorkflowRun(name: "Tests", status: "completed", conclusion: "success", workflowId: 1, runNumber: 11118)]
            let fresh = [GitHubAPI.WorkflowRun(name: "Tests", status: "completed", conclusion: "failure", workflowId: 1, runNumber: 10622)]
            let runs = GitHubAPI.newestRuns(fresh: fresh, previous: previous)
            try expectEqual(GitHubAPI.aggregate(workflowRuns: runs), .success)
        }

        test("newestRuns/freshWinsOnSameRun") {
            // Same run number = same run (or a re-run attempt): its status moved on.
            let previous = [GitHubAPI.WorkflowRun(name: "Tests", status: "in_progress", conclusion: nil, workflowId: 1, runNumber: 7)]
            let fresh = [GitHubAPI.WorkflowRun(name: "Tests", status: "completed", conclusion: "failure", workflowId: 1, runNumber: 7)]
            let runs = GitHubAPI.newestRuns(fresh: fresh, previous: previous)
            try expectEqual(GitHubAPI.aggregate(workflowRuns: runs), .failure)
        }

        // MARK: commit statuses

        func status(_ context: String, _ state: String) -> GitHubAPI.CommitStatus {
            GitHubAPI.CommitStatus(context: context, state: state, targetUrl: nil)
        }
        let green = GitHubAPI.WorkflowRun(name: "Tests", status: "completed", conclusion: "success")

        func parse(_ json: String) throws -> [GitHubAPI.CommitStatus] {
            let response = try JSONDecoder().decode(GitHubAPI.CommitStatusesResponse.self, from: Data(json.utf8))
            return GitHubAPI.commitStatuses(from: response)
        }

        test("commitStatuses/parsesContexts") {
            let json = """
            {"data":{"repository":{"ref":{"target":{"oid":"abc","status":{"contexts":[
              {"context":"bin/ci","state":"FAILURE","targetUrl":"https://ci.example/1"},
              {"context":"lint","state":"SUCCESS","targetUrl":null}
            ]}}}}}}
            """
            let statuses = try parse(json)
            try expectEqual(statuses, [
                GitHubAPI.CommitStatus(context: "bin/ci", state: "FAILURE", targetUrl: "https://ci.example/1", commitOid: "abc"),
                GitHubAPI.CommitStatus(context: "lint", state: "SUCCESS", targetUrl: nil, commitOid: "abc"),
            ])
            try expectEqual(statuses[0].logDescription, "bin/ci failure https://ci.example/1")
        }

        test("commitStatuses/nullStatusIsEmpty") {
            let json = #"{"data":{"repository":{"ref":{"target":{"oid":"abc","status":null}}}}}"#
            let statuses = try parse(json)
            try expectEqual(statuses, [])
        }

        test("commitStatuses/nullRefIsEmpty") {
            let json = #"{"data":{"repository":{"ref":null}}}"#
            let statuses = try parse(json)
            try expectEqual(statuses, [])
        }

        test("aggregate/statusFailureWithGreenRunsIsFailure") {
            try expectEqual(GitHubAPI.aggregate(workflowRuns: [green], commitStatuses: [status("bin/ci", "FAILURE")]), .failure)
        }

        test("aggregate/statusPendingWithGreenRunsIsPending") {
            try expectEqual(GitHubAPI.aggregate(workflowRuns: [green], commitStatuses: [status("bin/ci", "PENDING")]), .pending)
        }

        test("aggregate/statusesOnly") {
            try expectEqual(GitHubAPI.aggregate(workflowRuns: [], commitStatuses: [status("bin/ci", "SUCCESS")]), .success)
            try expectEqual(GitHubAPI.aggregate(workflowRuns: [], commitStatuses: [status("bin/ci", "FAILURE")]), .failure)
        }

        test("aggregate/statusErrorAndExpected") {
            try expectEqual(GitHubAPI.aggregate(workflowRuns: [], commitStatuses: [status("a", "ERROR")]), .failure)
            try expectEqual(GitHubAPI.aggregate(workflowRuns: [], commitStatuses: [status("a", "EXPECTED")]), .pending)
        }

        test("aggregate/statusStateIsCaseInsensitive") {
            try expectEqual(GitHubAPI.aggregate(workflowRuns: [], commitStatuses: [status("a", "failure")]), .failure)
        }

        test("aggregate/failureBeatsPendingAcrossRunsAndStatuses") {
            let running = GitHubAPI.WorkflowRun(status: "in_progress", conclusion: nil)
            try expectEqual(GitHubAPI.aggregate(workflowRuns: [running], commitStatuses: [status("a", "FAILURE")]), .failure)
        }

        test("aggregate/bothEmptyIsNone") {
            try expectEqual(GitHubAPI.aggregate(workflowRuns: [], commitStatuses: []), .none)
        }

        test("failingNames/mergesRunsThenStatusesDeduped") {
            let runs = [
                GitHubAPI.WorkflowRun(name: "Tests", status: "completed", conclusion: "failure"),
                green,
            ]
            let statuses = [
                status("bin/ci", "ERROR"),
                status("Tests", "FAILURE"),
                status("lint", "SUCCESS"),
                status("deploy", "PENDING"),
                status("bin/ci", "FAILURE"),
            ]
            try expectEqual(GitHubAPI.failingNames(in: runs, commitStatuses: statuses), ["Tests", "bin/ci"])
        }

        test("failureURL/prefersRunThenStatusLinkThenCommit") {
            let remote = GitHubRemote(owner: "o", repo: "r", originalURL: "git@github.com:o/r.git")
            let failedRun = GitHubAPI.WorkflowRun(name: "Tests", status: "completed", conclusion: "failure",
                                                  htmlUrl: "https://github.com/o/r/actions/runs/1")
            let linked = GitHubAPI.CommitStatus(context: "bin/ci", state: "FAILURE", targetUrl: "https://ci.example/1")
            let unlinked = GitHubAPI.CommitStatus(context: "bin/ci", state: "FAILURE", commitOid: "d483c99")
            let pending = GitHubAPI.CommitStatus(context: "bin/ci", state: "PENDING", commitOid: "d483c99")
            try expectEqual(GitHubAPI.failureURL(runs: [green, failedRun], commitStatuses: [linked], remote: remote),
                            "https://github.com/o/r/actions/runs/1")
            try expectEqual(GitHubAPI.failureURL(runs: [green], commitStatuses: [status("lint", "SUCCESS"), linked],
                                                 remote: remote),
                            "https://ci.example/1")
            try expectEqual(GitHubAPI.failureURL(runs: [green], commitStatuses: [unlinked], remote: remote),
                            "https://github.com/o/r/commit/d483c99")
            try expectEqual(GitHubAPI.failureURL(runs: [green], commitStatuses: [pending], remote: remote), nil)
            let fileLink = GitHubAPI.CommitStatus(context: "bin/ci", state: "FAILURE",
                                                  targetUrl: "file:///tmp/x.command", commitOid: "d483c99")
            try expectEqual(GitHubAPI.failureURL(runs: [green], commitStatuses: [fileLink], remote: remote),
                            "https://github.com/o/r/commit/d483c99")
        }

        test("newestRuns/dropsWorkflowsMissingFromFresh") {
            let previous = [GitHubAPI.WorkflowRun(name: "Old", status: "completed", conclusion: "failure", workflowId: 9, runNumber: 3)]
            let fresh = [GitHubAPI.WorkflowRun(name: "Tests", status: "completed", conclusion: "success", workflowId: 1, runNumber: 7)]
            let runs = GitHubAPI.newestRuns(fresh: fresh, previous: previous)
            try expectEqual(runs.map(\.workflowId), [1])
        }
    }

    // MARK: - PRClassifier

    private static func registerPRClassifierTests() {
        test("PRClassifier/draftBeatsEverything") {
            // Even a change-requested-on-my-own-PR draft is still just a draft.
            let f = PRClassifier.Facts(authorLogin: "thimo", isDraft: true, reviewDecision: "CHANGES_REQUESTED")
            try expectEqual(PRClassifier.classify(f, viewer: "thimo"), .draft)
        }

        test("PRClassifier/myPR_changesRequested") {
            let f = PRClassifier.Facts(authorLogin: "thimo", reviewDecision: "CHANGES_REQUESTED")
            try expectEqual(PRClassifier.classify(f, viewer: "thimo"), .mine(.changesRequestedOnMine))
        }

        test("PRClassifier/myPR_ciFailing") {
            let f = PRClassifier.Facts(authorLogin: "thimo", ciState: "FAILURE")
            try expectEqual(PRClassifier.classify(f, viewer: "thimo"), .mine(.ciFailingOnMine))
            let f2 = PRClassifier.Facts(authorLogin: "thimo", ciState: "ERROR")
            try expectEqual(PRClassifier.classify(f2, viewer: "thimo"), .mine(.ciFailingOnMine))
        }

        test("PRClassifier/myPR_changesRequestedBeatsCIFailure") {
            let f = PRClassifier.Facts(authorLogin: "thimo", reviewDecision: "CHANGES_REQUESTED", ciState: "FAILURE")
            try expectEqual(PRClassifier.classify(f, viewer: "thimo"), .mine(.changesRequestedOnMine))
        }

        test("PRClassifier/myPR_approved") {
            let f = PRClassifier.Facts(authorLogin: "thimo", reviewDecision: "APPROVED")
            try expectEqual(PRClassifier.classify(f, viewer: "thimo"), .mine(.approvedReadyToMerge))
        }

        test("PRClassifier/myPR_awaitingReview") {
            let f = PRClassifier.Facts(authorLogin: "thimo", reviewDecision: "REVIEW_REQUIRED")
            try expectEqual(PRClassifier.classify(f, viewer: "thimo"), .waiting(.awaitingReview))
        }

        test("PRClassifier/viewerCaseInsensitive_myPR") {
            let f = PRClassifier.Facts(authorLogin: "Thimo", reviewDecision: "APPROVED")
            try expectEqual(PRClassifier.classify(f, viewer: "thimo"), .mine(.approvedReadyToMerge))
        }

        test("PRClassifier/reviewRequested") {
            let f = PRClassifier.Facts(authorLogin: "octocat", requestedUserLogins: ["thimo"])
            try expectEqual(PRClassifier.classify(f, viewer: "thimo"), .mine(.reviewRequested))
        }

        test("PRClassifier/reviewRequested_viewerCaseInsensitive") {
            let f = PRClassifier.Facts(authorLogin: "octocat", requestedUserLogins: ["Thimo"])
            try expectEqual(PRClassifier.classify(f, viewer: "thimo"), .mine(.reviewRequested))
        }

        test("PRClassifier/teamRequestCountsAsMine") {
            let f = PRClassifier.Facts(authorLogin: "octocat", teamReviewRequested: true)
            try expectEqual(PRClassifier.classify(f, viewer: "thimo"), .mine(.reviewRequested))
        }

        test("PRClassifier/newCommitsAfterMyReview_isMine") {
            let reviewedAt = Date(timeIntervalSince1970: 1000)
            let commitAt = Date(timeIntervalSince1970: 2000)
            let f = PRClassifier.Facts(
                authorLogin: "octocat",
                myLatestReviewState: "APPROVED",
                myLatestReviewAt: reviewedAt,
                lastCommitAt: commitAt
            )
            try expectEqual(PRClassifier.classify(f, viewer: "thimo"), .mine(.newCommitsSinceReview))
        }

        test("PRClassifier/myReviewAfterLastCommit_isWaiting") {
            let commitAt = Date(timeIntervalSince1970: 1000)
            let reviewedAt = Date(timeIntervalSince1970: 2000)
            let f = PRClassifier.Facts(
                authorLogin: "octocat",
                myLatestReviewState: "APPROVED",
                myLatestReviewAt: reviewedAt,
                lastCommitAt: commitAt
            )
            try expectEqual(PRClassifier.classify(f, viewer: "thimo"), .waiting(.waitingOnAuthor))
        }

        test("PRClassifier/myReviewNoNewCommits_isWaiting") {
            let f = PRClassifier.Facts(
                authorLogin: "octocat",
                myLatestReviewState: "COMMENTED",
                myLatestReviewAt: Date(timeIntervalSince1970: 1000)
            )
            try expectEqual(PRClassifier.classify(f, viewer: "thimo"), .waiting(.waitingOnAuthor))
        }

        test("PRClassifier/botAuthor_notReviewedByMe_isWaitingBot") {
            let f = PRClassifier.Facts(authorLogin: "dependabot[bot]", authorIsBot: true)
            try expectEqual(PRClassifier.classify(f, viewer: "thimo"), .waiting(.bot))
        }

        test("PRClassifier/notInvolved") {
            let f = PRClassifier.Facts(authorLogin: "octocat")
            try expectEqual(PRClassifier.classify(f, viewer: "thimo"), .waiting(.notInvolved))
        }
    }

    // MARK: - PRAttention / PRCount

    private static func registerPRAttentionTests() {
        test("PRAttention/sortRankOrdering") {
            try expectEqual(PRAttention.mine(.reviewRequested).sortRank, 0)
            try expectEqual(PRAttention.waiting(.notInvolved).sortRank, 1)
            try expectEqual(PRAttention.waiting(.bot).sortRank, 2)
            try expectEqual(PRAttention.draft.sortRank, 3)
        }

        test("PRAttention/isMineAndIsDraft") {
            try expect(PRAttention.mine(.awaitingReview).isMine)
            try expect(!PRAttention.waiting(.notInvolved).isMine)
            try expect(PRAttention.draft.isDraft)
            try expect(!PRAttention.mine(.awaitingReview).isDraft)
            try expectEqual(PRAttention.draft.reason, .draft)
        }

        test("PRCount/derivedFromMixedSummaries_excludesDrafts") {
            let prs = [
                summary(number: 1, attention: .mine(.reviewRequested)),
                summary(number: 2, attention: .mine(.approvedReadyToMerge)),
                summary(number: 3, attention: .waiting(.notInvolved)),
                summary(number: 4, attention: .waiting(.bot)),
                summary(number: 5, attention: .draft, isDraft: true),
            ]
            let count = PRCount(prs: prs)
            try expectEqual(count.mine, 2)
            try expectEqual(count.waiting, 2)
            try expectEqual(count.total, 4)
        }
    }

    private static func summary(number: Int, attention: PRAttention, isDraft: Bool = false) -> PRSummary {
        PRSummary(
            number: number,
            title: "PR #\(number)",
            url: "https://github.com/o/r/pull/\(number)",
            authorLogin: "someone",
            isBotAuthor: false,
            isDraft: isDraft,
            attention: attention,
            updatedAt: Date(timeIntervalSince1970: Double(number))
        )
    }

    // MARK: - GitHubAPI.summaries(from:viewer:) fixture

    private static func registerSummariesFixtureTests() {
        test("GitHubAPI/summaries_fromFixture") {
            let json = """
            {"data":{"viewer":{"login":"thimo"},"repository":{"pullRequests":{"nodes":[
             {"number":14255,"title":"Fix flag parsing","url":"https://github.com/cli/cli/pull/14255","isDraft":false,
              "updatedAt":"2026-08-25T05:39:31Z","author":{"login":"BagToad","__typename":"User"},
              "reviewDecision":"REVIEW_REQUIRED",
              "reviewRequests":{"nodes":[{"requestedReviewer":null},{"requestedReviewer":{"__typename":"User","login":"sergiou87"}}]},
              "latestReviews":{"nodes":[{"author":{"login":"x"},"state":"COMMENTED","submittedAt":"2026-08-25T05:25:37Z"}]},
              "commits":{"nodes":[{"commit":{"committedDate":"2026-08-25T05:17:19Z","statusCheckRollup":{"state":"SUCCESS"}}}]}},
             {"number":100,"title":"Bump lodash","url":"https://github.com/o/r/pull/100","isDraft":false,
              "updatedAt":"2026-08-24T00:00:00Z","author":{"login":"dependabot[bot]","__typename":"Bot"},
              "reviewDecision":null,
              "reviewRequests":{"nodes":[]},
              "latestReviews":{"nodes":[]},
              "commits":{"nodes":[{"commit":{"committedDate":"2026-08-24T00:00:00Z","statusCheckRollup":null}}]}},
             {"number":101,"title":"Team-reviewed change","url":"https://github.com/o/r/pull/101","isDraft":false,
              "updatedAt":"2026-08-23T00:00:00Z","author":{"login":"octocat","__typename":"User"},
              "reviewDecision":null,
              "reviewRequests":{"nodes":[{"requestedReviewer":{"__typename":"Team","slug":"platform"}}]},
              "latestReviews":{"nodes":[]},
              "commits":{"nodes":[{"commit":{"committedDate":"2026-08-23T00:00:00Z","statusCheckRollup":null}}]}},
             {"number":102,"title":"PR from a deleted account","url":"https://github.com/o/r/pull/102","isDraft":false,
              "updatedAt":"2026-08-22T00:00:00Z","author":null,
              "reviewDecision":null,
              "reviewRequests":{"nodes":[]},
              "latestReviews":{"nodes":[]},
              "commits":{"nodes":[{"commit":{"committedDate":"2026-08-22T00:00:00Z","statusCheckRollup":null}}]}},
             {"number":103,"title":"Work in progress","url":"https://github.com/o/r/pull/103","isDraft":true,
              "updatedAt":"2026-08-21T00:00:00Z","author":{"login":"thimo","__typename":"User"},
              "reviewDecision":null,
              "reviewRequests":{"nodes":[]},
              "latestReviews":{"nodes":[]},
              "commits":{"nodes":[{"commit":{"committedDate":"2026-08-21T00:00:00Z","statusCheckRollup":null}}]}}
            ]}}}}
            """
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let response = try decoder.decode(GitHubAPI.PullRequestsResponse.self, from: Data(json.utf8))
            let summaries = GitHubAPI.summaries(from: response, viewer: "thimo")
            try expectEqual(summaries.count, 5)

            let byNumber = Dictionary(uniqueKeysWithValues: summaries.map { ($0.number, $0) })

            // Neither reviewed by nor requested of thimo — waiting, not involved.
            try expectEqual(byNumber[14255]?.attention, .waiting(.notInvolved))

            // Bot author, thimo not involved — waiting, bot.
            try expectEqual(byNumber[100]?.isBotAuthor, true)
            try expectEqual(byNumber[100]?.attention, .waiting(.bot))

            // Team review requested — counts as mine.
            try expectEqual(byNumber[101]?.attention, .mine(.reviewRequested))

            // Deleted author decodes to an empty login, not involved.
            try expectEqual(byNumber[102]?.authorLogin, "")
            try expectEqual(byNumber[102]?.attention, .waiting(.notInvolved))

            // My own draft — draft outranks everything else.
            try expectEqual(byNumber[103]?.attention, .draft)
        }
    }

    // MARK: - GitHubAPI.issueSummaries(from:viewer:) fixture

    private static func registerIssueSummariesFixtureTests() {
        test("GitHubAPI/issueSummaries_fromFixture") {
            let json = """
            {"data":{"viewer":{"login":"thimo"},"repository":{"pullRequests":{"nodes":[]},"issues":{"totalCount":3,"nodes":[
             {"number":10,"title":"Crash on launch","url":"https://github.com/o/r/issues/10",
              "updatedAt":"2026-08-25T05:39:31Z","author":{"login":"octocat","__typename":"User"},
              "assignees":{"nodes":[{"login":"Thimo"}]}},
             {"number":11,"title":"Feature request","url":"https://github.com/o/r/issues/11",
              "updatedAt":"2026-08-24T00:00:00Z","author":{"login":"someoneelse","__typename":"User"},
              "assignees":{"nodes":[]}},
             {"number":12,"title":"Issue from a deleted account","url":"https://github.com/o/r/issues/12",
              "updatedAt":"2026-08-23T00:00:00Z","author":null,
              "assignees":{"nodes":[]}}
            ]}}}}
            """
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let response = try decoder.decode(GitHubAPI.PullRequestsResponse.self, from: Data(json.utf8))
            let issues = GitHubAPI.issueSummaries(from: response, viewer: "thimo")
            try expectEqual(issues.count, 3)

            let byNumber = Dictionary(uniqueKeysWithValues: issues.map { ($0.number, $0) })

            // Assignee login differs only in case from the viewer login —
            // still counts as assigned to me.
            try expectEqual(byNumber[10]?.isAssignedToMe, true)
            try expectEqual(byNumber[11]?.isAssignedToMe, false)

            // Deleted author decodes to an empty login, not assigned.
            try expectEqual(byNumber[12]?.authorLogin, "")
            try expectEqual(byNumber[12]?.isAssignedToMe, false)

            // Authored-by-me: case-insensitive like the assignee match,
            // and a deleted author never matches — not even an empty viewer.
            let mine = GitHubAPI.issueSummaries(from: response, viewer: "OctoCat")
            try expectEqual(mine.first { $0.number == 10 }?.isAuthoredByMe, true)
            try expectEqual(byNumber[10]?.isAuthoredByMe, false)
            let noViewer = GitHubAPI.issueSummaries(from: response, viewer: "")
            try expectEqual(noViewer.first { $0.number == 12 }?.isAuthoredByMe, false)

            try expectEqual(response.data.repository?.issues?.totalCount, 3)
        }

        test("GitHubAPI/issueSummaries_responseWithoutIssuesKey_returnsEmpty") {
            // A response captured before issues were added to the query (or
            // a fixture that only covers PRs) has no `issues` key at all —
            // must decode and return an empty list rather than throwing.
            let json = """
            {"data":{"viewer":{"login":"thimo"},"repository":{"pullRequests":{"nodes":[]}}}}
            """
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let response = try decoder.decode(GitHubAPI.PullRequestsResponse.self, from: Data(json.utf8))
            try expect(response.data.repository?.issues == nil)
            try expectEqual(GitHubAPI.issueSummaries(from: response, viewer: "thimo"), [])
        }

        test("GitHubAPI/issueSummaries_fromFixture_withLabels") {
            let json = """
            {"data":{"viewer":{"login":"thimo"},"repository":{"pullRequests":{"nodes":[]},"issues":{"totalCount":2,"nodes":[
             {"number":20,"title":"Nice to have","url":"https://github.com/o/r/issues/20",
              "updatedAt":"2026-08-25T00:00:00Z","author":{"login":"octocat","__typename":"User"},
              "assignees":{"nodes":[]},"labels":{"nodes":[{"name":"Someday"},{"name":"good first issue"}]}},
             {"number":21,"title":"No labels here","url":"https://github.com/o/r/issues/21",
              "updatedAt":"2026-08-24T00:00:00Z","author":{"login":"octocat","__typename":"User"},
              "assignees":{"nodes":[]}}
            ]}}}}
            """
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let response = try decoder.decode(GitHubAPI.PullRequestsResponse.self, from: Data(json.utf8))
            let issues = GitHubAPI.issueSummaries(from: response, viewer: "thimo")
            let byNumber = Dictionary(uniqueKeysWithValues: issues.map { ($0.number, $0) })

            try expectEqual(byNumber[20]?.labels, ["Someday", "good first issue"])
            // No `labels` key on this node at all — decodes to empty, not
            // a thrown error (the connection itself is optional).
            try expectEqual(byNumber[21]?.labels, [])
        }
    }

    // MARK: - IssueSummary.isIgnored(label:)

    private static func registerIssueSummaryIsIgnoredTests() {
        test("IssueSummary/isIgnored_caseInsensitiveMatch") {
            let issue = issue(number: 1, isAssignedToMe: false, labels: ["Someday"])
            try expect(issue.isIgnored(label: "someday"))
            try expect(issue.isIgnored(label: "SOMEDAY"))
            try expect(issue.isIgnored(label: "Someday"))
        }

        test("IssueSummary/isIgnored_trimsWhitespace") {
            let issue = issue(number: 1, isAssignedToMe: false, labels: ["someday"])
            try expect(issue.isIgnored(label: "  someday  "))
        }

        test("IssueSummary/isIgnored_noMatchingLabel_isFalse") {
            let issue = issue(number: 1, isAssignedToMe: false, labels: ["bug"])
            try expect(!issue.isIgnored(label: "someday"))
        }

        test("IssueSummary/isIgnored_emptyLabel_isAlwaysFalse") {
            // Empty/whitespace-only label means the feature is off —
            // nothing should ever match, even an issue that (oddly)
            // carries an empty-string label itself.
            let issue = issue(number: 1, isAssignedToMe: false, labels: [""])
            try expect(!issue.isIgnored(label: ""))
            try expect(!issue.isIgnored(label: "   "))
        }
    }

    // MARK: - IssueCount

    private static func registerIssueCountTests() {
        test("IssueCount/derivedFromIssueList") {
            let issues = [
                issue(number: 1, isAssignedToMe: true),
                issue(number: 2, isAssignedToMe: true),
                issue(number: 3, isAssignedToMe: false),
            ]
            let count = IssueCount(issues: issues, totalOpen: 3, ignoringLabel: "")
            try expectEqual(count.mine, 2)
            try expectEqual(count.other, 1)
            try expectEqual(count.ignored, 0)
            try expectEqual(count.total, 3)
        }

        test("IssueCount/totalOpenExceedsListed_otherUsesTotal") {
            // Only the 50 most recently updated issues are fetched — a
            // repo with more open issues than that still needs an
            // accurate "other" count, derived from the GraphQL total.
            let issues = [issue(number: 1, isAssignedToMe: true)]
            let count = IssueCount(issues: issues, totalOpen: 60, ignoringLabel: "")
            try expectEqual(count.mine, 1)
            try expectEqual(count.other, 59)
        }

        test("IssueCount/emptyIsEmpty") {
            try expect(IssueCount(issues: [], totalOpen: 0, ignoringLabel: "").isEmpty)
            try expect(!IssueCount(issues: [], totalOpen: 1, ignoringLabel: "").isEmpty)
        }

        test("IssueCount/ignoredLabel_excludesFromMineAndOther") {
            let issues = [
                issue(number: 1, isAssignedToMe: true, labels: ["someday"]),
                issue(number: 2, isAssignedToMe: true),
                issue(number: 3, isAssignedToMe: false),
            ]
            let count = IssueCount(issues: issues, totalOpen: 3, ignoringLabel: "someday")
            // #1 is both assigned to me and labelled — ignored wins.
            try expectEqual(count.mine, 1)
            try expectEqual(count.other, 1)
            try expectEqual(count.ignored, 1)
            try expectEqual(count.total, 2)
        }

        test("IssueCount/onlyIgnoredIssues_isEmpty") {
            // A repo whose only open issues are all ignored reads as
            // "nothing to do" — no badge, all-clear allowed.
            let issues = [
                issue(number: 1, isAssignedToMe: true, labels: ["someday"]),
                issue(number: 2, isAssignedToMe: false, labels: ["Someday"]),
            ]
            let count = IssueCount(issues: issues, totalOpen: 2, ignoringLabel: "someday")
            try expectEqual(count.mine, 0)
            try expectEqual(count.other, 0)
            try expectEqual(count.ignored, 2)
            try expect(count.isEmpty)
        }

        test("IssueCount/ignoredLabel_totalOpenExceedsListed") {
            // Without the server-side counts, ignored issues outside the
            // 50 fetched land in `other` — their labels are unknown.
            let issues = [issue(number: 1, isAssignedToMe: false, labels: ["someday"])]
            let count = IssueCount(issues: issues, totalOpen: 60, ignoringLabel: "someday")
            try expectEqual(count.mine, 0)
            try expectEqual(count.ignored, 1)
            try expectEqual(count.other, 59)
        }

        test("IssueCount/unclaimed_countsAsMine") {
            // Solo repo: nothing assigned, two unclaimed — those need the
            // viewer; the third (somebody else's) is the muted tail.
            let issues = [
                issue(number: 1, isAssignedToMe: false, isUnclaimed: true),
                issue(number: 2, isAssignedToMe: false, isUnclaimed: true),
                issue(number: 3, isAssignedToMe: false),
            ]
            let count = IssueCount(issues: issues, totalOpen: 3, unclaimedOpen: 2, ignoringLabel: "")
            try expectEqual(count.mine, 2)
            try expectEqual(count.other, 1)
        }

        test("IssueCount/unclaimed_usesExactTotalBeyondListed") {
            // 120 open, 100 unassigned, only one listed: the unclaimed
            // share comes from the GraphQL total, not the listed rows.
            let issues = [issue(number: 1, isAssignedToMe: false, isUnclaimed: true)]
            let count = IssueCount(issues: issues, totalOpen: 120, unclaimedOpen: 100, ignoringLabel: "")
            try expectEqual(count.mine, 100)
            try expectEqual(count.other, 20)
        }

        test("IssueCount/unclaimed_ignoredLabelStillWins") {
            let issues = [
                issue(number: 1, isAssignedToMe: false, isUnclaimed: true, labels: ["someday"]),
                issue(number: 2, isAssignedToMe: false, isUnclaimed: true),
            ]
            let count = IssueCount(issues: issues, totalOpen: 2, unclaimedOpen: 2, ignoringLabel: "someday")
            try expectEqual(count.mine, 1)
            try expectEqual(count.other, 0)
            try expectEqual(count.ignored, 1)
        }

        test("GitHubAPI/viewerCanAct_needsAdminOrMaintainOnLiveRepo") {
            try expect(GitHubAPI.viewerCanAct(onRepoWithPermission: "ADMIN"))
            try expect(GitHubAPI.viewerCanAct(onRepoWithPermission: "MAINTAIN"))
            // Write access is what a whole team has — not "yours".
            for permission in ["WRITE", "TRIAGE", "READ"] {
                try expect(!GitHubAPI.viewerCanAct(onRepoWithPermission: permission))
            }
            try expect(!GitHubAPI.viewerCanAct(onRepoWithPermission: nil))
            try expect(!GitHubAPI.viewerCanAct(onRepoWithPermission: "ADMIN", isArchived: true))
        }

        test("IssueCount/exactIgnored_coversParkedIssuesBeyondListed") {
            // 70 open, all unassigned, all labelled — but only one is in
            // the listed window. Without the server counts the other 69
            // would read as "need you" and pin the repo.
            let issues = [issue(number: 1, isAssignedToMe: false, isUnclaimed: true, labels: ["someday"])]
            let exact = ExactIgnoredIssueCounts(label: "someday", total: 70, unclaimed: 70)
            let count = IssueCount(
                issues: issues, totalOpen: 70, unclaimedOpen: 70,
                exactIgnored: exact, ignoringLabel: "someday"
            )
            try expectEqual(count.mine, 0)
            try expectEqual(count.other, 0)
            try expectEqual(count.ignored, 70)
            try expect(count.isEmpty)
        }

        test("IssueCount/listedRowsAreAFloorWithoutTotals") {
            // No totals (older cache, or a caller that has none): the
            // count still agrees with the rows on screen.
            let issues = [issue(number: 1, isAssignedToMe: false, isUnclaimed: true)]
            let count = IssueCount(issues: issues, totalOpen: 1, ignoringLabel: "")
            try expectEqual(count.mine, 1)
            try expectEqual(count.other, 0)
        }

        test("GitHubRepoStatus/exactIgnored_onlyForTheLabelItWasFetchedFor") {
            let status = GitHubRepoStatus(
                openIssueCount: 70,
                exactIgnoredIssues: ExactIgnoredIssueCounts(label: "someday", total: 70, unclaimed: 0)
            )
            try expect(status.issueCount(ignoringLabel: " Someday ").isEmpty)
            // Label just changed in Settings — the old counts don't apply.
            try expectEqual(status.issueCount(ignoringLabel: "icebox").other, 70)
        }

        test("GitHubAPI/signals_gatesUnclaimedCountsOnViewerCanAct") {
            func signals(permission: String) throws -> GitHubAPI.RepoSignals {
                let json = """
                {"data":{"viewer":{"login":"thimo"},"repository":{"viewerPermission":"\(permission)",
                 "isArchived":false,"pullRequests":{"nodes":[]},
                 "issues":{"totalCount":9,"nodes":[]},"unassignedIssues":{"totalCount":7},
                 "ignoredIssues":{"totalCount":4},"ignoredUnassignedIssues":{"totalCount":3}}}}
                """
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let response = try decoder.decode(GitHubAPI.PullRequestsResponse.self, from: Data(json.utf8))
                return GitHubAPI.signals(from: response, ignoredLabel: "someday")
            }
            let admin = try signals(permission: "ADMIN")
            try expectEqual(admin.unclaimedIssueCount, 7)
            try expectEqual(admin.exactIgnoredIssues, ExactIgnoredIssueCounts(label: "someday", total: 4, unclaimed: 3))
            let writer = try signals(permission: "WRITE")
            try expectEqual(writer.unclaimedIssueCount, 0)
            try expectEqual(writer.exactIgnoredIssues, ExactIgnoredIssueCounts(label: "someday", total: 4, unclaimed: 0))
        }

        test("GitHubAPI/issueSummaries_unclaimedOnlyWhenViewerCanAct") {
            func summaries(permission: String) throws -> [IssueSummary] {
                let json = """
                {"data":{"viewer":{"login":"thimo"},"repository":{"viewerPermission":"\(permission)",
                 "pullRequests":{"nodes":[]},"issues":{"totalCount":2,"nodes":[
                 {"number":1,"title":"Nobody's","url":"https://github.com/o/r/issues/1",
                  "updatedAt":"2026-08-25T00:00:00Z","author":null,"assignees":{"nodes":[]}},
                 {"number":2,"title":"Somebody's","url":"https://github.com/o/r/issues/2",
                  "updatedAt":"2026-08-24T00:00:00Z","author":null,"assignees":{"nodes":[{"login":"octocat"}]}}
                ]}}}}
                """
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let response = try decoder.decode(GitHubAPI.PullRequestsResponse.self, from: Data(json.utf8))
                return GitHubAPI.issueSummaries(from: response, viewer: "thimo")
            }
            let admin = try summaries(permission: "ADMIN")
            try expectEqual(admin.map(\.isUnclaimed), [true, false])
            try expectEqual(admin.map(\.needsMe), [true, false])
            // Someone else's project: unassigned there isn't the viewer's job.
            let reader = try summaries(permission: "READ")
            try expectEqual(reader.map(\.needsMe), [false, false])
        }
    }

    private static func issue(
        number: Int,
        isAssignedToMe: Bool,
        isUnclaimed: Bool = false,
        labels: [String] = []
    ) -> IssueSummary {
        IssueSummary(
            number: number,
            title: "Issue #\(number)",
            url: "https://github.com/o/r/issues/\(number)",
            authorLogin: "someone",
            isAssignedToMe: isAssignedToMe,
            isUnclaimed: isUnclaimed,
            updatedAt: Date(timeIntervalSince1970: Double(number)),
            labels: labels
        )
    }

    // MARK: - GitHubRepoStatus legacy cache decoding

    private static func registerLegacyCacheTests() {
        test("GitHubRepoStatus/decodesLegacyCacheWithoutPrs") {
            // Old cache files carried `prCount: {humans, bots}` and no `prs`
            // key. Decoding should ignore the stale key rather than fail —
            // and the fields added for issues should default too, since
            // this cache predates them entirely.
            let json = """
            {"prCount":{"humans":1,"bots":2},"ciStatus":"success","fetchedAt":"2026-08-25T00:00:00Z"}
            """
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let status = try decoder.decode(GitHubRepoStatus.self, from: Data(json.utf8))
            try expectEqual(status.prs, [])
            try expect(status.prCount.isEmpty)
            try expect(status.slug == nil)
            try expectEqual(status.issues, [])
            try expectEqual(status.openIssueCount, 0)
            try expect(status.issueCount(ignoringLabel: "").isEmpty)
        }

        test("IssueSummary/decodesLegacyCacheWithoutLabels") {
            // The on-disk github-status.json cache holds issues written
            // before `labels` existed. A synthesized decoder would throw
            // on the missing key; the custom decoder must default to [].
            let json = """
            {"number":1,"title":"t","url":"u","authorLogin":"x","isAssignedToMe":false,
             "updatedAt":"2026-08-25T00:00:00Z"}
            """
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let issue = try decoder.decode(IssueSummary.self, from: Data(json.utf8))
            try expectEqual(issue.labels, [])
            try expect(!issue.isIgnored(label: "someday"))
        }
    }

    // MARK: - Primary clone per slug

    private static func registerPrimaryCloneTests() {
        let a = URL(fileURLWithPath: "/r/electrolyte")
        let b = URL(fileURLWithPath: "/r/electrolyte-calcium")
        let c = URL(fileURLWithPath: "/r/electrolyte-natrium")
        let other = URL(fileURLWithPath: "/r/web")
        let unknown = URL(fileURLWithPath: "/r/local-only")

        test("PrimaryClonePicker/firstInOrderWinsPerSlug") {
            let slugs = [a: "org/el", b: "org/el", c: "org/el", other: "org/web"]
            let primary = PrimaryClonePicker.primaryURLs(orderedURLs: [b, a, c, other], slugs: slugs)
            try expectEqual(primary, [b, other])
        }

        test("PrimaryClonePicker/unknownSlugIsAlwaysPrimary") {
            let slugs = [a: "org/el", b: "org/el"]
            let primary = PrimaryClonePicker.primaryURLs(orderedURLs: [a, unknown, b], slugs: slugs)
            try expectEqual(primary, [a, unknown])
        }

        test("GitHubRepoStatus/withoutRemoteWideSignals_dropsPRsAndIssues_keepsCI") {
            let pr = PRSummary(
                number: 1, title: "t", url: "u", authorLogin: "x", isBotAuthor: false,
                isDraft: false, attention: .waiting(.notInvolved), updatedAt: Date()
            )
            let issue = IssueSummary(
                number: 2, title: "i", url: "u2", authorLogin: "y", isAssignedToMe: true, updatedAt: Date()
            )
            let status = GitHubRepoStatus(
                prs: [pr], issues: [issue], ciStatus: .failure, failingCheckNames: ["lint"],
                slug: "org/el", openIssueCount: 1
            )
            let stripped = status.withoutRemoteWideSignals
            try expectEqual(stripped.prs, [])
            try expectEqual(stripped.issues, [])
            try expectEqual(stripped.openIssueCount, 0)
            try expectEqual(stripped.ciStatus, .failure)
            try expectEqual(stripped.failingCheckNames, ["lint"])
            try expectEqual(stripped.slug, "org/el")
        }
    }

    // MARK: - PRReason labels

    private static func registerPRReasonLabelTests() {
        test("PRReason/labels") {
            try expectEqual(PRReason.changesRequestedOnMine.label, "changes requested")
            try expectEqual(PRReason.ciFailingOnMine.label, "CI failing")
            try expectEqual(PRReason.approvedReadyToMerge.label, "approved · merge")
            try expectEqual(PRReason.reviewRequested.label, "your review requested")
            try expectEqual(PRReason.newCommitsSinceReview.label, "new commits since your review")
            try expectEqual(PRReason.awaitingReview.label, "waiting for review")
            try expectEqual(PRReason.waitingOnAuthor.label, "waiting on @<author>")
            try expectEqual(PRReason.notInvolved.label, "")
            try expectEqual(PRReason.bot.label, "bot")
            try expectEqual(PRReason.draft.label, "draft")
        }
    }
}
