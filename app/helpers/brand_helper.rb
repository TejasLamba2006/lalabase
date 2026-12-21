# frozen_string_literal: true

# Org recognition color — view binding (Phase 3). Converts the effective color into the
# CSS variable form (raw RGB channels for `rgb(var(--brand) / <alpha-value>)`) and
# returns the inline override for the <html> tag. The source is ALWAYS the resolver
# (User::OrgColorSettings#effective_color) -> the ≥2 gate and the OFF sentinel are
# decided centrally there, NOT duplicated here.
module BrandHelper
  delegate :hex_to_rgb_channels, to: :'User::OrgColorSettings'

  # Inline style value "--brand: r g b;" for the current user in the current org,
  # otherwise nil (no override -> :root default = lime-200 applies -> no recognition signal).
  def brand_style_for(user, organisation)
    return nil unless user && organisation

    rgb = hex_to_rgb_channels(user.org_colors.effective_color(organisation))
    rgb && "--brand: #{rgb};"
  end
end
