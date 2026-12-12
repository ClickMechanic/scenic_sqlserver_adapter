require 'strscan'

module Scenic
  module Adapters
    class SqlServer

      # Removes the CREATE VIEW header from the module text SQL Server keeps in
      # sys.sql_modules and returns the query that follows it.
      #
      # The header is read token by token the way T-SQL reads it (quoted and
      # bracketed names, nested block comments, column list, WITH attributes),
      # so text inside a name or a comment can never be taken for the AS that
      # ends the header. Anything that is not a recognisable header, or whose
      # comments could be read more than one way, is rejected rather than
      # guessed at, because the returned body is executed again by create_view.
      class ViewDefinition
        class UnrecognizedError < StandardError; end

        IDENTIFIER_CHAR = /[\p{L}\p{N}_@#$]/
        REGULAR_IDENTIFIER = /[\p{L}_@#]#{IDENTIFIER_CHAR}*/
        BRACKETED_IDENTIFIER = /\[(?:[^\]]|\]\])*\]/
        QUOTED_IDENTIFIER = /"(?:[^"]|"")*"/
        MAX_NAME_PARTS = 4
        VIEW_ATTRIBUTES = %w[ENCRYPTION SCHEMABINDING VIEW_METADATA].freeze
        LINE_COMMENT = /--[^\r\n\v\f\u0085\u2028\u2029]*/
        LINE_COMMENT_END = /\r?\n|\z/

        def self.body(definition)
          new(definition).body
        end

        def initialize(definition)
          raise UnrecognizedError, 'view definition is not available' if definition.nil?
          @scanner = StringScanner.new(definition.to_s)
        end

        def body
          skip_trivia
          keyword!('CREATE')
          keyword!('ALTER') if keyword?('OR')
          keyword!('VIEW')
          name!
          column_list! if punctuation?('(')
          attributes! if keyword?('WITH')
          keyword!('AS', skip_trailing_trivia: false)

          query = scanner.rest.strip
          fail!('view body is empty') if query.empty?
          query
        end

        private

        attr_reader :scanner

        def name!
          identifier!
          parts = 1
          while punctuation?('.')
            parts += 1
            fail!('view name has too many parts') if parts > MAX_NAME_PARTS
            identifier!
          end
        end

        def column_list!
          identifier!
          identifier! while punctuation?(',')
          punctuation!(')')
        end

        def attributes!
          attribute!
          attribute! while punctuation?(',')
        end

        def attribute!
          return if VIEW_ATTRIBUTES.any? { |attribute| keyword?(attribute) }
          fail!('unrecognized view attribute')
        end

        def identifier!
          token = scanner.scan(BRACKETED_IDENTIFIER) ||
            scanner.scan(QUOTED_IDENTIFIER) ||
            scanner.scan(REGULAR_IDENTIFIER)
          fail!('expected an identifier') unless token
          skip_trivia
        end

        def keyword?(word, skip_trailing_trivia: true)
          return false unless scanner.scan(/#{word}(?!#{IDENTIFIER_CHAR})/i)
          skip_trivia if skip_trailing_trivia
          true
        end

        def keyword!(word, **options)
          fail!("expected #{word}") unless keyword?(word, **options)
        end

        def punctuation?(char)
          return false unless scanner.scan(Regexp.new(Regexp.escape(char)))
          skip_trivia
          true
        end

        def punctuation!(char)
          fail!("expected #{char}") unless punctuation?(char)
        end

        def skip_trivia
          loop do
            scanner.skip(/\s+/)
            if scanner.scan(LINE_COMMENT)
              fail!('ambiguous line break in comment') unless scanner.check(LINE_COMMENT_END)
            elsif scanner.check(%r{/\*})
              skip_block_comment
            else
              break
            end
          end
        end

        # T-SQL block comments nest. Inside the header, a block comment that
        # also contains a line-comment marker is refused instead of resolving
        # which of the two ends first.
        def skip_block_comment
          depth = 0
          loop do
            if scanner.scan(%r{/\*})
              depth += 1
            elsif scanner.scan(%r{\*/})
              depth -= 1
              return if depth.zero?
            elsif scanner.check(/--/)
              fail!('line comment marker inside block comment')
            elsif scanner.eos?
              fail!('unterminated block comment')
            else
              scanner.getch
            end
          end
        end

        def fail!(reason)
          raise UnrecognizedError, "unrecognized view definition: #{reason}"
        end
      end

    end
  end
end
