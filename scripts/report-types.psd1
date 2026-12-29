@{
    Remote = 'origin'
    Branch = 'main'
    SiteUrl = 'https://lyao972.github.io/ai-daily.github.io'
    Types = @{
        ai = @{
            Directory = 'AI reports'
            Title = 'AI 深度日报'
            Standard = 'docs/AI日报生成规范.md'
        }
        finance = @{
            Directory = 'Finance reports'
            Title = '财经日报'
            Standard = 'docs/财经日报生成规范.md'
        }
        industry = @{
            Directory = 'Industry reports'
            Title = '每日一个随机行业洞察'
            Standard = 'docs/行业洞察生成规范.md'
            NotifyBeforePublish = $true
        }
    }
}
