# gen.py DIR K N FORM: module `big` with K exported functions (and K/10 types with an impl each),
# N modules that each import one name from it in the given FORM, and a main that imports them all.
import sys, os, shutil
d, K, N, form = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
shutil.rmtree(d, ignore_errors=True); os.makedirs(d)
open(d + '/medaka.toml', 'w').write('[project]\nname = "imp"\n')
big = []
for i in range(K):
    big.append(f'export\nf{i} : Int -> Int\nf{i} x = x + {i}\n')
for i in range(K // 10):
    big.append(f'public export data T{i} = A{i} Int | B{i}\n\nexport impl Display T{i} where\n  display _ = "t{i}"\n')
open(d + '/big.mdk', 'w').write('\n'.join(big))
for j in range(N):
    if form == 'named': imp, call = 'import big.{f1}', 'f1'
    elif form == 'bare': imp, call = 'import big', 'Big.f1'
    elif form == 'as': imp, call = 'import big as B', 'B.f1'
    elif form == 'star': imp, call = 'import big.*', 'f1'
    open(d + f'/m{j}.mdk', 'w').write(f'{imp}\n\nexport\ng{j} : Int -> Int\ng{j} x = {call} x + {j}\n')
main = [f'import m{j}.{{g{j}}}' for j in range(N)]
body = ' + '.join(f'g{j} 1' for j in range(min(N, 5))) or '0'
open(d + '/main.mdk', 'w').write('\n'.join(main) + f'\n\nmain = println ({body})\n')
