"""Run the offline UI in an isolated Chrome profile, without browser dependencies."""
import os
import subprocess
import tempfile
from pathlib import Path

page = Path(__file__).with_name('prototype.html').read_text()
checks = '''<script>
try {
 const click = sel => document.querySelector(sel).click();
 const has = s => {if(!document.body.innerText.includes(s)) throw Error(s)};
 const fits = () => {if(document.documentElement.scrollWidth>innerWidth) throw Error('overflow')};
 has('ДЕМО'); has('macOS'); fits();
 click('[data-mode="1"]'); has('Умный');
 click('#mini'); has('Подробнее'); fits(); click('#chart'); has('История');
 click('[data-page="2"]'); has('Кривая'); fits();
 click('[data-page="3"]'); has('CPU'); fits(); click('#keys'); has('Tp0Y');
 click('[data-page="0"]');click('#theme');
 for(const [i,label] of ['В норме','Температура растёт','Нет данных CPU','Возврат не подтверждён','Без вентилятора'].entries()){
   const s=document.querySelector('#scene');s.selectedIndex=i;s.dispatchEvent(new Event('change'));has(label);fits();
 }
 click('[data-mode="3"]');has('Наблюдение');
 document.title='PASS';
} catch(e) {document.title='FAIL '+e.message}
</script>'''
chrome = os.environ.get('CHROME', '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome')
for width in (380, 760, 1150):
    with tempfile.TemporaryDirectory(dir=os.environ.get('TMPDIR')) as folder:
        path = Path(folder).resolve() / 'ui.html'
        path.write_text(page.replace('</body>', checks + '</body>'))
        result = subprocess.run([chrome, '--headless', '--disable-background-networking', '--no-first-run',
            '--user-data-dir='+folder+'/profile', '--window-size='+str(width)+',900', '--dump-dom', path.as_uri()],
            capture_output=True, text=True, timeout=25, check=True)
        title = result.stdout.partition('<title>')[2].partition('</title>')[0]
        assert title == 'PASS', (width,title)
        print(width,title)
