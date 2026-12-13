module Scenic
  module Adapters
    class SqlServer

      class View < Scenic::View
        # Scenic::View#to_schema writes the definition into an unquoted heredoc,
        # so view text read from the database would be evaluated as Ruby when
        # schema.rb is loaded. String#inspect yields a literal that cannot
        # interpolate or be terminated early by the view text.
        def to_schema
          %{  create_view #{name.inspect}, sql_definition: #{definition.inspect}\n}
        end
      end

    end
  end
end
