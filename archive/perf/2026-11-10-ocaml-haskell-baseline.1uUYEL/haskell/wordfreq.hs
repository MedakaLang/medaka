-- Strings and a String-keyed ordered map: join 200k words, split them, count each.
import qualified Data.Map.Strict as M
import qualified Data.Text as T

mkWords :: Int -> [T.Text] -> [T.Text]
mkWords n acc =
  if n == 0 then acc else mkWords (n - 1) (T.pack ("w" ++ show (n * 7919 `rem` 5000)) : acc)

count :: [T.Text] -> M.Map T.Text Int -> M.Map T.Text Int
count ws m = case ws of
  [] -> m
  (w : rest) -> count rest (M.insertWith (\a b -> a + b) w 1 m)

workload :: () -> Int
workload _ =
  let text = T.intercalate (T.pack " ") (mkWords 200000 [])
      m = count (T.splitOn (T.pack " ") text) M.empty
      weight = M.foldlWithKey' (\a k v -> a + v * T.length k) 0 m
   in M.size m + weight

main :: IO ()
main = putStrLn (show (workload ()))
