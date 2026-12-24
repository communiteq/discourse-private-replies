# frozen_string_literal: true

# name: discourse-private-replies
# about: Communiteq private replies plugin
# version: 2026.12.0
# authors: Communiteq
# url: https://www.communiteq.com/discoursehosting/kb/discourse-private-replies-plugin
# meta_topic_id: 146712

enabled_site_setting :private_replies_enabled

register_svg_icon "user-secret" if respond_to?(:register_svg_icon)

require_relative 'lib/discourse_private_replies/engine.rb'

module ::DiscoursePrivateReplies
  def DiscoursePrivateReplies.can_see_all_posts?(user, topic)
    return false if user.nil? || user.anonymous? # anonymous users don't have the id method

    # staff can see all
    return true if user.staff?

    # topic owner can see all
    return true if topic && user.id == topic.user.id

    # topic participants can see all
    return true if SiteSetting.private_replies_participants_can_see_all && topic && Post.where(topic_id: topic.id, user_id: user.id).count > 0

    # specific trust level can see all
    min_trust_level = SiteSetting.private_replies_min_trust_level_to_see_all
    if (min_trust_level >= 0) && (min_trust_level < 5)
      return true if user.has_trust_level?(TrustLevel[min_trust_level])
    end

    # specific groups can see all
    return true if (SiteSetting.private_replies_groups_can_see_all.split('|').map(&:to_i) & user.groups.pluck(:id)).count > 0

    # same primary group as topic owner can see all
    if SiteSetting.private_replies_topic_starter_primary_group_can_see_all && topic
      if topic.user && !topic.user.anonymous? && topic.user.primary_group_id
        groupids = Group.find(topic.user.primary_group_id).users.pluck(:id)
        return true if groupids.include? user.id
      end
    end

    false
  end

  def DiscoursePrivateReplies.can_see_post_if_author_among(user, topic)
    userids = []
    Group.where("id in (?)", SiteSetting.private_replies_see_all_from_groups.split('|')).each do |g|
      userids += g.users.pluck(:id)
    end
    userids = userids + [ topic.user.id ] if topic
    userids = userids + [ user.id ] if user && !user.anonymous? # anonymous users don't have the id method
    userids.uniq
  end

  # Topic ids that have private replies switched on. Reads the values through the
  # boolean type so that both "t" and "true" are understood.
  def DiscoursePrivateReplies.protected_topic_ids
    boolean_type = ActiveModel::Type::Boolean.new
    TopicCustomField
      .where(name: 'private_replies')
      .pluck(:topic_id, :value)
      .select { |_, value| boolean_type.cast(value) }
      .map(&:first)
      .uniq
  end
end

after_initialize do

  # hide posts from the /raw/tid/pid route
  module PrivateRepliesPostGuardian
    def can_see_post?(post)
      return true if is_admin?

      return false unless super

      if SiteSetting.private_replies_enabled && post.topic&.custom_fields&.[]('private_replies')
        return true if DiscoursePrivateReplies.can_see_all_posts?(@user, post.topic)

        userids = DiscoursePrivateReplies.can_see_post_if_author_among(@user, post.topic)
        return false unless userids.include? post.user.id
      end

      true
    end
  end

  module ::PostGuardian
    prepend PrivateRepliesPostGuardian
  end

  # hide posts from the regular topic stream
  module PatchTopicView

    def participants
      result = super
      if SiteSetting.private_replies_enabled && @topic&.custom_fields&.[]('private_replies')
        if !@user || !DiscoursePrivateReplies.can_see_all_posts?(@user, @topic)
          userids = DiscoursePrivateReplies.can_see_post_if_author_among(@user, @topic)
          result.select! { |key, _| userids.include?(key) }
        end
      end
      result
    end

    # hide posts at the lowest level
    def unfiltered_posts
      result = super

      if SiteSetting.private_replies_enabled && @topic&.custom_fields&.[]('private_replies')
        if !@user || !DiscoursePrivateReplies.can_see_all_posts?(@user, @topic)
          userids = DiscoursePrivateReplies.can_see_post_if_author_among(@user, @topic)
          result = result.where('(posts.post_number = 1 OR posts.user_id IN (?))', userids)
        end
      end
      result
    end

    # filter posts_by_ids does not seem to use unfiltered_posts ?! WHY...
    # so we need to filter that separately
    def filter_posts_by_ids(post_ids)
      @posts = super(post_ids)
      if SiteSetting.private_replies_enabled && @topic&.custom_fields&.[]('private_replies')
        if !@user || !DiscoursePrivateReplies.can_see_all_posts?(@user, @topic)
          userids = DiscoursePrivateReplies.can_see_post_if_author_among(@user, @topic)
          @posts = @posts.where('(posts.post_number = 1 OR posts.user_id IN (?))', userids)
        end
      end
      @posts
    end
  end

  module PatchTopicViewDetailsSerializer
    def last_poster
      if SiteSetting.private_replies_enabled && object.topic&.custom_fields&.[]('private_replies')
        if !scope.user || !DiscoursePrivateReplies.can_see_all_posts?(scope.user, object.topic)
          userids = DiscoursePrivateReplies.can_see_post_if_author_among(scope.user, object.topic)
          return object.topic.user unless userids.include?(object.topic.last_poster&.id)
        end
      end
      super
    end
  end

  module PatchTopicPostersSummary
    def initialize(topic, options = {})
      super
      if SiteSetting.private_replies_enabled && @topic&.custom_fields&.[]('private_replies')
        @filter_userids = DiscoursePrivateReplies.can_see_post_if_author_among(@user, @topic)
      else
        @filter_userids = nil
      end
    end

    def summary
      result = super
      if @filter_userids
        result.select! { |v| @filter_userids.include?(v.user.id) }
      end
      result
    end
  end

  # hide posts from search results
  module PatchSearch
    def execute(readonly_mode: @readonly_mode)
      super

      if SiteSetting.private_replies_enabled && !DiscoursePrivateReplies.can_see_all_posts?(@guardian.user, nil)
        userids = DiscoursePrivateReplies.can_see_post_if_author_among(@guardian.user, nil)

        protected_topics = DiscoursePrivateReplies.protected_topic_ids

        @results.posts.delete_if do |post|
          next false unless protected_topics.include? post.topic_id # leave unprotected topics alone
          next false if userids.include? post.user_id               # show staff and own posts
          next false if post.user_id == post.topic.user_id          # show topic starter posts
          next false if @guardian.user&.id == post.topic.user_id    # show all posts to topic owner
          true
        end
      end

      @results
    end
  end

  # hide posts from user profile -> activity
  class ::UserAction
    module PrivateRepliesApplyCommonFilters
      def apply_common_filters(builder, user_id, guardian, ignore_private_messages = false)
        if SiteSetting.private_replies_enabled && !DiscoursePrivateReplies.can_see_all_posts?(guardian.user, nil)
          userids = DiscoursePrivateReplies.can_see_post_if_author_among(guardian.user, nil)
          userid_list = (userids.presence || [-1]).join(',')
          viewer_id = guardian.user&.id || -1
          protected_topic_list = DiscoursePrivateReplies.protected_topic_ids

          if protected_topic_list.present?
            builder.where(<<~SQL)
              (a.target_topic_id IS NULL OR
               a.target_topic_id NOT IN (#{protected_topic_list.join(',')}) OR
               a.acting_user_id = t.user_id OR
               t.user_id = #{viewer_id} OR
               a.acting_user_id IN (#{userid_list}))
            SQL
          end
        end
        super(builder, user_id, guardian, ignore_private_messages)
      end
    end
    singleton_class.prepend PrivateRepliesApplyCommonFilters
  end

  # hide posts from digest and mlm-summary
  module PrivateRepliesTopicClassMethods
    # either the topic is unprotected, or it is the first post number, or it is the user's own topic, or the users posts can be seen
    # @TODO this does not implement private_replies_topic_starter_primary_group_can_see_all
    def for_digest(user, since, opts = nil)
      topics = super
      # check if we are actually joining on posts, we are for MLM summary but we are not for digest
      if SiteSetting.private_replies_enabled && !DiscoursePrivateReplies.can_see_all_posts?(user, nil) && topics.to_sql.include?('INNER JOIN "posts"')
        userid_list = (DiscoursePrivateReplies.can_see_post_if_author_among(user, nil).presence || [-1]).join(',')
        protected_topic_list = (DiscoursePrivateReplies.protected_topic_ids.presence || [-1]).join(',')
        topics = topics.where("(topics.id NOT IN (#{protected_topic_list}) OR posts.post_number = 1 OR topics.user_id = #{user&.id || -1} OR posts.user_id IN (#{userid_list}))")
      end
      topics
    end
  end

  class ::Topic
    singleton_class.prepend PrivateRepliesTopicClassMethods
  end

  class ::TopicView
    prepend PatchTopicView
  end

  class ::TopicPostersSummary
    prepend PatchTopicPostersSummary
  end

  class ::TopicViewDetailsSerializer
    prepend PatchTopicViewDetailsSerializer
  end

  class ::Search
    prepend PatchSearch
  end

  Topic.register_custom_field_type('private_replies', :boolean)
  add_to_serializer(:topic_view, :private_replies) do
    !!object.topic.custom_fields['private_replies']
  end

  add_to_serializer(:topic_view, :private_replies_limited, include_condition: -> { object.topic.custom_fields['private_replies'] }) do
    !DiscoursePrivateReplies.can_see_all_posts?(scope&.user, object.topic)
  end

  Discourse::Application.routes.append do
    mount ::DiscoursePrivateReplies::Engine, at: "/private_replies"
  end

  on(:topic_created) do |topic|
    if SiteSetting.private_replies_enabled
      if (SiteSetting.private_replies_on_selected_categories_only == false) || topic&.category&.custom_fields&.dig('private_replies_enabled')
        if topic&.category&.custom_fields&.dig('private_replies_default_enabled')
          topic.custom_fields['private_replies'] = true
          topic.save_custom_fields
        end
      end
    end
  end

  Site.preloaded_category_custom_fields << 'private_replies_default_enabled'
  Site.preloaded_category_custom_fields << 'private_replies_enabled'

  add_preloaded_topic_list_custom_field("private_replies")
end

