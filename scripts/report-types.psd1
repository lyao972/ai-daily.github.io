@{
    Remote = 'origin'
    Branch = 'main'
    SiteUrl = 'https://lyao972.github.io/ai-daily.github.io'
    SummaryMinCharacters = 500
    SummaryMaxCharacters = 800
    Types = @{
        ai = @{
            Directory = 'AI reports'
            Title = 'AI 深度日报'
            Standard = 'docs/AI日报生成规范.md'
            MinBodyCharacters = 9000
            MaxBodyCharacters = 12000
        }
        finance = @{
            Directory = 'Finance reports'
            Title = '财经日报'
            Standard = 'docs/财经日报生成规范.md'
            RequireFactChecks = $true
            MinBodyCharacters = 9000
            MaxBodyCharacters = 12000
        }
        culture = @{
            Directory = 'Culture reports'
            Title = '每日一地 · 社会人文'
            Standard = 'docs/社会人文日报生成规范.md'
            MinBodyCharacters = 2500
            MaxBodyCharacters = 3500
            TimingMode = 'Research'
            TopicPool = 'docs/社会人文选题池.md'
            QQDelivery = 'Published'
            SummaryMinCharacters = 350
            SummaryMaxCharacters = 500
        }
        industry = @{
            Directory = 'Industry reports'
            Title = '每日一个随机行业洞察'
            Standard = 'docs/行业洞察生成规范.md'
            MinBodyCharacters = 2500
            MaxBodyCharacters = 3500
            TimingMode = 'Research'
            TopicPool = 'docs/行业洞察选题池.md'
            QQDelivery = 'BeforePublish'
            SummaryMinCharacters = 350
            SummaryMaxCharacters = 500
        }
    }
}
